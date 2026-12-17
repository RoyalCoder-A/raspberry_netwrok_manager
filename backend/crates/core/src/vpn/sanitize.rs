//! The `.ovpn` sanitizer: the security boundary between an uploaded config
//! and the `openvpn` process.
//!
//! The text is tokenized the way OpenVPN tokenizes a config file, every
//! directive is checked against [`ALLOWED`] / [`DROPPED`] (everything else is
//! rejected), and the accepted directives are **re-emitted from their
//! tokens** (quoted where needed). OpenVPN therefore reads exactly the tokens
//! that were checked here, whatever quoting tricks the upload used.
//!
//! Error messages contain the line number and, if it looks like a directive
//! name, the directive, but never other file content (it may hold keys).
//!
//! Pushed options are limited by the server-owned [`PULL_FILTERS`]: pushed
//! default-gateway and DNS options are dropped, pushed IPv4 subnet routes
//! are kept, and pushed IPv6 routes are all dropped. OpenVPN's filters
//! match raw text before unescaping, so a `\` or quote in the middle of an
//! option name (`r\edirect-gateway`) could disguise it; the filters
//! therefore key on the first character, which can't be disguised (a
//! leading quote or `\` is dropped), and drop every pushed option starting
//! with `r`, `d` or `b` except plain IPv4 routes and two harmless route
//! settings. Accepted remaining risk: a server can still push a single wide
//! IPv4 route (/1–/7, e.g. `128.0.0.0 128.0.0.0`).

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use crate::{Error, Result};

/// Max size of an uploaded config in bytes.
pub const CONFIG_MAX_BYTES: usize = 256 * 1024;

/// Socket mark (`SO_MARK`) of OpenVPN's own tunnel packets, set by the
/// server-owned `mark` directive. Policy routes ([`crate::routing`]) never
/// match packets with this mark, so the tunnel itself is never routed into
/// a tunnel or blocked by a kill switch.
pub const VPN_SOCKET_MARK: u32 = 0x5300;

/// How the arguments of an allowed directive are checked. Arguments never
/// contain control characters (checked for every line) and are re-quoted on
/// output, so they can't inject further directives.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Args {
    /// Any number of plain arguments (none of these directives reads or
    /// writes files or runs anything).
    Any,
    /// No arguments.
    None,
    /// Exactly one decimal integer.
    Number,
    /// One user/group name (`[A-Za-z0-9_.-]`).
    Name,
    /// `proto`: one protocol name.
    Proto,
    /// `remote host [port] [proto]`.
    Remote,
    /// `route network [netmask] [gateway] [metric]`; default routes dropped.
    Route,
    /// `route-ipv6 network/bits [gateway] [metric]`; prefixes shorter than
    /// /8 dropped.
    RouteIpv6,
}

/// Directives copied to the generated config, with their argument rule.
///
/// Only client-side options that neither read nor write files nor run
/// programs. Grouped by purpose:
/// - mode: `client`, `tls-client`, `pull`, `topology`;
/// - connection: `proto`, `remote`, `remote-random`,
///   `remote-random-hostname`, `port`, `rport`, `nobind`, `float`,
///   `resolv-retry`, `connect-retry`, `connect-retry-max`,
///   `connect-timeout`, `server-poll-timeout`, `explicit-exit-notify`,
///   `persist-key`, `persist-tun`, `persist-remote-ip`, `persist-local-ip`;
/// - TLS / crypto: `remote-cert-tls`, `remote-cert-ku`, `remote-cert-eku`,
///   `verify-x509-name`, `peer-fingerprint`, `tls-version-min`,
///   `tls-version-max`, `tls-cipher`, `tls-ciphersuites`, `tls-groups`,
///   `tls-cert-profile`, `tls-timeout`, `hand-window`, `tran-window`,
///   `cipher`, `data-ciphers`, `data-ciphers-fallback`, `ncp-ciphers`,
///   `auth`, `key-direction`, `auth-nocache`,
///   `mute-replay-warnings`, `replay-window`, `reneg-sec`, `reneg-bytes`,
///   `reneg-pkts`, `push-peer-info`;
/// - compression: `comp-lzo`, `compress`, `allow-compression`;
/// - MTU / buffers: `tun-mtu`, `tun-mtu-extra`, `link-mtu`, `mssfix`,
///   `fragment`, `mtu-disc`, `sndbuf`, `rcvbuf`, `txqueuelen`, `fast-io`,
///   `tun-ipv6`;
/// - liveness: `keepalive`, `ping`, `ping-restart`, `ping-exit`,
///   `ping-timer-rem`, `inactive`;
/// - logging and privileges: `verb`, `mute`, `user`, `group`;
/// - routing (subnet routes only): `route`, `route-ipv6`, `route-metric`,
///   `route-delay`, `route-gateway`, `route-nopull`, `ifconfig-nowarn`
///   (`allow-pull-fqdn` is dropped: it would let a pushed route use a
///   hostname that resolves to `0.0.0.0`);
/// - inline-only material: `ca`, `cert`, `key`, `tls-auth`, `tls-crypt`,
///   `tls-crypt-v2`, `extra-certs` are only accepted as inline blocks (see
///   [`INLINE_BLOCKS`]); with a file argument they are rejected.
const ALLOWED: &[(&str, Args)] = &[
    ("client", Args::None),
    ("tls-client", Args::None),
    ("pull", Args::None),
    ("topology", Args::Any),
    ("proto", Args::Proto),
    ("remote", Args::Remote),
    ("remote-random", Args::None),
    ("remote-random-hostname", Args::None),
    ("port", Args::Number),
    ("rport", Args::Number),
    ("nobind", Args::None),
    ("float", Args::None),
    ("resolv-retry", Args::Any),
    ("connect-retry", Args::Any),
    ("connect-retry-max", Args::Number),
    ("connect-timeout", Args::Number),
    ("server-poll-timeout", Args::Any),
    ("explicit-exit-notify", Args::Any),
    ("persist-key", Args::None),
    ("persist-tun", Args::None),
    ("persist-remote-ip", Args::None),
    ("persist-local-ip", Args::None),
    ("remote-cert-tls", Args::Any),
    ("remote-cert-ku", Args::Any),
    ("remote-cert-eku", Args::Any),
    ("verify-x509-name", Args::Any),
    ("peer-fingerprint", Args::Any),
    ("tls-version-min", Args::Any),
    ("tls-version-max", Args::Any),
    ("tls-cipher", Args::Any),
    ("tls-ciphersuites", Args::Any),
    ("tls-groups", Args::Any),
    ("tls-cert-profile", Args::Any),
    ("tls-timeout", Args::Number),
    ("hand-window", Args::Number),
    ("tran-window", Args::Number),
    ("cipher", Args::Any),
    ("data-ciphers", Args::Any),
    ("data-ciphers-fallback", Args::Any),
    ("ncp-ciphers", Args::Any),
    ("auth", Args::Any),
    ("key-direction", Args::Number),
    ("auth-nocache", Args::None),
    ("mute-replay-warnings", Args::None),
    ("replay-window", Args::Any),
    ("reneg-sec", Args::Any),
    ("reneg-bytes", Args::Number),
    ("reneg-pkts", Args::Number),
    ("push-peer-info", Args::None),
    ("comp-lzo", Args::Any),
    ("compress", Args::Any),
    ("allow-compression", Args::Any),
    ("tun-mtu", Args::Number),
    ("tun-mtu-extra", Args::Number),
    ("link-mtu", Args::Number),
    ("mssfix", Args::Any),
    ("fragment", Args::Any),
    ("mtu-disc", Args::Any),
    ("sndbuf", Args::Number),
    ("rcvbuf", Args::Number),
    ("txqueuelen", Args::Number),
    ("fast-io", Args::None),
    ("tun-ipv6", Args::None),
    ("keepalive", Args::Any),
    ("ping", Args::Number),
    ("ping-restart", Args::Number),
    ("ping-exit", Args::Number),
    ("ping-timer-rem", Args::None),
    ("inactive", Args::Any),
    ("verb", Args::Number),
    ("mute", Args::Number),
    ("user", Args::Name),
    ("group", Args::Name),
    ("route", Args::Route),
    ("route-ipv6", Args::RouteIpv6),
    ("route-metric", Args::Number),
    ("route-delay", Args::Any),
    ("route-gateway", Args::Any),
    ("route-nopull", Args::None),
    ("ifconfig-nowarn", Args::None),
];

/// Directives that are removed and reported in `ignored`:
/// - script and DNS hooks (never run: the generated config sets
///   `script-security 1`);
/// - default-gateway changes (a tunnel is never the default route),
///   including `allow-pull-fqdn` (pushed routes must stay dotted quads);
/// - directives the server owns (`dev`, `dev-type`, `auth-user-pass <file>`,
///   `http-proxy*`, `auth-retry`, `pull-filter`, `mark`);
/// - Windows-only options that are meaningless on the Pi.
///
/// `dev`/`dev-type` with a `tap` value and `auth-user-pass` are special-cased
/// in [`sanitize`].
const DROPPED: &[&str] = &[
    "script-security",
    "up",
    "down",
    "down-pre",
    "up-delay",
    "up-restart",
    "route-up",
    "route-pre-down",
    "ipchange",
    "plugin",
    "dhcp-option",
    "block-outside-dns",
    "setenv",
    "setenv-safe",
    "register-dns",
    "redirect-gateway",
    "redirect-private",
    "allow-pull-fqdn",
    "dev",
    "dev-type",
    "http-proxy",
    "http-proxy-option",
    "http-proxy-user-pass",
    "http-proxy-retry",
    "http-proxy-timeout",
    "auth-retry",
    "pull-filter",
    "mark",
    "ip-win32",
    "route-method",
    "windows-driver",
    "dhcp-renew",
    "dhcp-release",
    "tap-sleep",
    "allow-nonadmin",
];

/// Inline blocks (`<tag>…</tag>`) that are accepted and copied.
const INLINE_BLOCKS: &[&str] = &[
    "ca",
    "cert",
    "key",
    "tls-auth",
    "tls-crypt",
    "tls-crypt-v2",
    "extra-certs",
    "auth-user-pass",
];

/// One accepted element of a config.
#[derive(Clone, PartialEq, Eq)]
enum Item {
    /// A directive, as tokens (`tokens[0]` is the name without `--`).
    Directive(Vec<String>),
    /// A bare `auth-user-pass` (credentials come from the server-owned
    /// `auth.txt`). Kept in the stored source as a marker, never emitted to
    /// the generated config.
    AuthUserPass,
    /// An inline block: tag and body lines.
    Block(String, Vec<String>),
}

/// A sanitized config. `Debug` is redacted (inline blocks hold keys).
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Sanitized {
    items: Vec<Item>,
    /// Human-readable list of removed directives, e.g. `"line 7: redirect-gateway"`.
    pub(crate) ignored: Vec<String>,
}

impl std::fmt::Debug for Sanitized {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Sanitized")
            .field("items", &self.items.len())
            .field("ignored", &self.ignored)
            .finish()
    }
}

/// Server-owned settings appended by [`Sanitized::generate`].
pub(crate) struct Tail<'a> {
    /// Tunnel device, `rvpn<id>`.
    pub(crate) device: &'a str,
    /// Absolute path of `auth.txt`, if credentials are stored.
    pub(crate) auth_file: Option<&'a str>,
    /// `(host, port, proxy-auth.txt path if Basic auth)`.
    pub(crate) proxy: Option<(&'a str, u16, Option<&'a str>)>,
}

impl Sanitized {
    /// Whether the config needs a username and password from the server
    /// (it has an `auth-user-pass` directive without an inline block).
    pub(crate) fn needs_credentials(&self) -> bool {
        self.items.iter().any(|i| matches!(i, Item::AuthUserPass)) && !self.has_inline_auth()
    }

    fn has_inline_auth(&self) -> bool {
        self.items
            .iter()
            .any(|i| matches!(i, Item::Block(tag, _) if tag == "auth-user-pass"))
    }

    /// Whether every remote is reached over TCP (needed for `http-proxy`).
    /// The effective protocol of a `remote` is its own protocol argument,
    /// else the last `proto`, else OpenVPN's default (UDP). Every `proto`
    /// directive must be TCP, too.
    pub(crate) fn tcp_only(&self) -> bool {
        let mut protos = self.items.iter().filter_map(|item| match item {
            Item::Directive(t) if t[0] == "proto" => Some(is_tcp(&t[1])),
            _ => None,
        });
        // Without any `proto`, OpenVPN defaults to UDP.
        let global_tcp = protos
            .next()
            .is_some_and(|first| first && protos.all(|tcp| tcp));
        self.items.iter().all(|item| match item {
            Item::Directive(t) if t[0] == "remote" => match t.get(3) {
                Some(proto) => is_tcp(proto),
                None => global_tcp,
            },
            _ => true,
        })
    }

    /// The text stored as `source.ovpn`. Sanitizing it again yields the same
    /// items and no `ignored` entries.
    pub(crate) fn source(&self) -> String {
        let mut out = String::new();
        for item in &self.items {
            render_item(&mut out, item);
        }
        out
    }

    /// The `openvpn.conf` text: the sanitized directives followed by the
    /// server-owned tail. A bare `auth-user-pass` is never emitted, and an
    /// inline `<auth-user-pass>` block is skipped when `tail.auth_file` is
    /// set (stored credentials take precedence).
    ///
    /// Errors ([`Error::InvalidInput`]): a tail line (`auth-user-pass
    /// <path>`, `http-proxy …`) that OpenVPN couldn't read (see
    /// [`line_fits`]).
    pub(crate) fn generate(&self, tail: &Tail<'_>) -> Result<String> {
        let mut out = String::new();
        for item in &self.items {
            match item {
                Item::AuthUserPass => {}
                Item::Block(tag, _) if tag == "auth-user-pass" && tail.auth_file.is_some() => {}
                _ => render_item(&mut out, item),
            }
        }
        out.push_str("# --- managed by rpi-netmgr ---\n");
        push_line(&mut out, &["dev", tail.device]);
        out.push_str("dev-type tun\nscript-security 1\nauth-retry none\n");
        // OpenVPN parses the value with `atoi`, so it must be decimal.
        push_line(&mut out, &["mark", &VPN_SOCKET_MARK.to_string()]);
        for (action, text) in PULL_FILTERS {
            out.push_str("pull-filter ");
            out.push_str(action);
            out.push(' ');
            push_quoted(&mut out, text);
            out.push('\n');
        }
        if let Some(auth) = tail.auth_file {
            push_checked(
                &mut out,
                &["auth-user-pass", auth],
                "the VPN directory path is too long",
            )?;
        }
        if let Some((host, port, auth)) = tail.proxy {
            let port = port.to_string();
            let tokens: &[&str] = match auth {
                Some(file) => &["http-proxy", host, &port, file, "basic"],
                None => &["http-proxy", host, &port],
            };
            push_checked(&mut out, tokens, "proxy host is too long")?;
        }
        Ok(out)
    }
}

fn is_tcp(proto: &str) -> bool {
    matches!(
        proto,
        "tcp" | "tcp4" | "tcp6" | "tcp-client" | "tcp4-client" | "tcp6-client"
    )
}

fn render_item(out: &mut String, item: &Item) {
    match item {
        Item::Directive(tokens) => {
            let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();
            push_line(out, &refs);
        }
        Item::AuthUserPass => out.push_str("auth-user-pass\n"),
        Item::Block(tag, body) => {
            out.push('<');
            out.push_str(tag);
            out.push_str(">\n");
            for line in body {
                out.push_str(line);
                out.push('\n');
            }
            out.push_str("</");
            out.push_str(tag);
            out.push_str(">\n");
        }
    }
}

/// Server-owned `pull-filter`s, in order; OpenVPN applies the first match.
///
/// OpenVPN's filter is a raw prefix match on the pushed line (only leading
/// whitespace skipped), and the line is tokenized afterwards, where `\`
/// escapes and quotes may appear anywhere in a token (`r\edirect-gateway`
/// parses as `redirect-gateway`). Such tricks can change every character
/// of the option name except the first one, so the list filters on the
/// first character:
/// 1. a pushed line starting with `"`, `'` or `\` is dropped, so the first
///    character is always the option's real first letter;
/// 2. accepted: `route-gateway ` and `route-metric ` (harmless), and IPv4
///    routes written as `route` + exactly one space + a network starting
///    with `1`-`9`. Pushed networks and netmasks must be dotted quads in
///    pull mode (`allow-pull-fqdn` is dropped from uploads), and the kernel
///    rejects host bits, so these can't form a /0 (a /1–/7 route remains
///    possible, see the module docs). An accept only matches the literal
///    text, so an escaped variant (`rout\e 0.0.0.0 …`) never matches one;
/// 3. every other pushed option starting with `r`, `d` or `b` is dropped,
///    escaped or not. This covers `redirect-gateway`/`redirect-private`,
///    `route` with other networks or whitespace, all `route-ipv6`,
///    `dhcp-option`, `dns` and `block-outside-dns`; it also drops harmless
///    ones (`register-dns`, `route-delay`, `rcvbuf`, `block-ipv6`, …).
///
/// The options a tunnel needs (`ifconfig`, `ifconfig-ipv6`, `topology`,
/// `ping`, `ping-restart`, `peer-id`, `cipher`, `tun-mtu`, `auth-token`,
/// `key-derivation`, `protocol-flags`, `explicit-exit-notify`) start with
/// other letters and pass unfiltered.
const PULL_FILTERS: &[(&str, &str)] = &[
    ("ignore", "\""),
    ("ignore", "'"),
    ("ignore", "\\"),
    ("accept", "route-gateway "),
    ("accept", "route-metric "),
    ("accept", "route 1"),
    ("accept", "route 2"),
    ("accept", "route 3"),
    ("accept", "route 4"),
    ("accept", "route 5"),
    ("accept", "route 6"),
    ("accept", "route 7"),
    ("accept", "route 8"),
    ("accept", "route 9"),
    ("ignore", "r"),
    ("ignore", "d"),
    ("ignore", "b"),
];

/// OpenVPN's `OPTION_LINE_SIZE`: a config line (with its newline) must be
/// shorter than this.
const OPTION_LINE_SIZE: usize = 256;
/// OpenVPN's `MAX_PARMS`: max tokens per line, including the directive.
const MAX_PARMS: usize = 16;

/// Whether OpenVPN can read the line rendered from `tokens`: fewer than
/// [`OPTION_LINE_SIZE`] bytes including the newline, and at most
/// [`MAX_PARMS`] tokens. (Inline block bodies are read differently and
/// aren't subject to this.)
fn line_fits(tokens: &[&str]) -> bool {
    let mut line = String::new();
    push_line(&mut line, tokens);
    tokens.len() <= MAX_PARMS && line.len() < OPTION_LINE_SIZE
}

/// [`push_line`] if the line fits, else `InvalidInput(msg)`.
fn push_checked(out: &mut String, tokens: &[&str], msg: &str) -> Result<()> {
    if !line_fits(tokens) {
        return Err(invalid(msg));
    }
    push_line(out, tokens);
    Ok(())
}

/// Appends one config line, quoting tokens that need it.
fn push_line(out: &mut String, tokens: &[&str]) {
    for (i, token) in tokens.iter().enumerate() {
        if i > 0 {
            out.push(' ');
        }
        push_token(out, token);
    }
    out.push('\n');
}

/// Appends `token` bare if it only has unambiguous characters, else in
/// double quotes with `\` and `"` escaped (OpenVPN's quoting rules).
fn push_token(out: &mut String, token: &str) {
    let plain = !token.is_empty()
        && !token.starts_with(['#', ';', '<'])
        && token.chars().all(|c| {
            c.is_ascii_alphanumeric()
                || matches!(c, '.' | '-' | '_' | ':' | '/' | '@' | '+' | '=' | ',')
        });
    if plain {
        out.push_str(token);
        return;
    }
    push_quoted(out, token);
}

/// Appends `token` in double quotes with `\` and `"` escaped, so OpenVPN
/// reads exactly `token`.
fn push_quoted(out: &mut String, token: &str) {
    out.push('"');
    for c in token.chars() {
        if matches!(c, '\\' | '"') {
            out.push('\\');
        }
        out.push(c);
    }
    out.push('"');
}

/// Sanitizes an uploaded config (see the module docs and the rule tables).
///
/// Errors ([`Error::InvalidInput`]): over [`CONFIG_MAX_BYTES`], NUL or other
/// control characters, unterminated quotes or blocks, a rejected or unknown
/// directive, a file-path `ca`/`cert`/`key`/`tls-auth`/`tls-crypt`/…, `tap`
/// mode, invalid arguments, or no `remote`.
pub(crate) fn sanitize(text: &str) -> Result<Sanitized> {
    if text.len() > CONFIG_MAX_BYTES {
        return Err(invalid(format!(
            "config is larger than {} KiB",
            CONFIG_MAX_BYTES / 1024
        )));
    }
    if text.contains('\0') {
        return Err(invalid("config must not contain NUL characters"));
    }
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);

    let mut items = Vec::new();
    let mut ignored = Vec::new();
    let mut lines = text
        .split('\n')
        .enumerate()
        .map(|(i, l)| (i + 1, l.strip_suffix('\r').unwrap_or(l)));

    while let Some((n, line)) = lines.next() {
        if line.chars().any(|c| c.is_control() && c != '\t') {
            return Err(line_err(n, None, "contains control characters"));
        }
        let tokens = tokenize(line).map_err(|msg| line_err(n, None, msg))?;
        let Some(first) = tokens.first() else {
            continue;
        };

        // Inline block.
        if let Some(rest) = first.strip_prefix('<') {
            let tag = rest.strip_suffix('>').unwrap_or("");
            if tokens.len() != 1 || !INLINE_BLOCKS.contains(&tag) {
                return Err(line_err(n, Some(first), "is not supported"));
            }
            let close = format!("</{tag}>");
            let mut body = Vec::new();
            loop {
                let Some((m, l)) = lines.next() else {
                    return Err(line_err(n, Some(first), "has no closing tag"));
                };
                if l.trim() == close {
                    break;
                }
                // OpenVPN ends a block at any line *starting* with the
                // closing tag, so no tag-like text may appear inside.
                if l.contains('<') {
                    return Err(line_err(m, None, "unexpected '<' inside an inline block"));
                }
                if l.chars().any(|c| c.is_control() && c != '\t') {
                    return Err(line_err(m, None, "contains control characters"));
                }
                body.push(l.to_owned());
            }
            items.push(Item::Block(tag.to_owned(), body));
            continue;
        }

        let name = first.strip_prefix("--").unwrap_or(first).to_owned();
        let args = &tokens[1..];

        match name.as_str() {
            "auth-user-pass" => {
                if !args.is_empty() {
                    ignored.push(format!("line {n}: auth-user-pass (file argument)"));
                }
                if !items.contains(&Item::AuthUserPass) {
                    items.push(Item::AuthUserPass);
                }
                continue;
            }
            "dev" | "dev-type" if args.first().is_some_and(|a| a.starts_with("tap")) => {
                return Err(line_err(n, Some(&name), "tap mode is not supported"));
            }
            "ca" | "cert" | "key" | "tls-auth" | "tls-crypt" | "tls-crypt-v2" | "extra-certs" => {
                return Err(line_err(
                    n,
                    Some(&name),
                    "must be an inline <block>, not a file path",
                ));
            }
            _ => {}
        }

        if DROPPED.contains(&name.as_str()) {
            ignored.push(format!("line {n}: {name}"));
            continue;
        }

        let Some(&(_, rule)) = ALLOWED.iter().find(|(d, _)| *d == name) else {
            return Err(line_err(n, Some(&name), "is not supported"));
        };
        match check_args(rule, args) {
            Ok(true) => {
                let mut tokens = tokens;
                tokens[0] = name;
                let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();
                if !line_fits(&refs) {
                    return Err(line_err(n, Some(&tokens[0]), "is too long"));
                }
                items.push(Item::Directive(tokens));
            }
            Ok(false) => ignored.push(format!("line {n}: {name} (default route)")),
            Err(msg) => return Err(line_err(n, Some(&name), msg)),
        }
    }

    if !items
        .iter()
        .any(|i| matches!(i, Item::Directive(t) if t[0] == "remote"))
    {
        return Err(invalid("config has no remote"));
    }
    Ok(Sanitized { items, ignored })
}

/// Checks the arguments. `Ok(false)` means "drop" (default route).
fn check_args(rule: Args, args: &[String]) -> std::result::Result<bool, &'static str> {
    let number = |s: &str| !s.is_empty() && s.len() <= 10 && s.bytes().all(|b| b.is_ascii_digit());
    match rule {
        Args::Any => Ok(true),
        Args::None if args.is_empty() => Ok(true),
        Args::None => Err("takes no arguments"),
        Args::Number if args.len() == 1 && number(&args[0]) => Ok(true),
        Args::Number => Err("needs one number"),
        Args::Name
            if args.len() == 1
                && args[0].len() <= 32
                && args[0]
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-')) =>
        {
            Ok(true)
        }
        Args::Name => Err("needs one plain name"),
        Args::Proto if args.len() == 1 && is_proto(&args[0]) => Ok(true),
        Args::Proto => Err("needs one protocol"),
        Args::Remote => match args {
            [_] => Ok(true),
            [_, port] if number(port) => Ok(true),
            [_, port, proto] if number(port) && is_proto(proto) => Ok(true),
            _ => Err("needs a host, optional port and optional protocol"),
        },
        Args::Route => {
            if args.is_empty() || args.len() > 4 {
                return Err("has invalid arguments");
            }
            // OpenVPN parses network and netmask leniently (`0`, `0x0`,
            // `128.0`, …), so the network can't be checked reliably. The
            // prefix length comes from the netmask alone: it must be a
            // strict, contiguous dotted quad. Without a netmask the route
            // is a /32 host route.
            let prefix = match args.get(1) {
                None => 32,
                Some(mask) => {
                    let mask = u32::from(
                        mask.parse::<Ipv4Addr>()
                            .map_err(|_| "needs a dotted netmask")?,
                    );
                    if mask.leading_ones() + mask.trailing_zeros() != 32 {
                        return Err("needs a contiguous netmask");
                    }
                    mask.leading_ones()
                }
            };
            // /0 is the default route, /1 the `def1` halves.
            Ok(prefix > 1)
        }
        Args::RouteIpv6 => {
            if args.is_empty() || args.len() > 3 {
                return Err("has invalid arguments");
            }
            // Strict `addr/len`: `Ipv6Addr` plus 1-3 decimal digits.
            let (addr, bits) = args[0]
                .split_once('/')
                .ok_or("needs an address/length prefix")?;
            let bits = Some(bits)
                .filter(|b| (1..=3).contains(&b.len()) && b.bytes().all(|c| c.is_ascii_digit()))
                .and_then(|b| b.parse::<u8>().ok())
                .filter(|b| *b <= 128)
                .ok_or("has an invalid prefix")?;
            if addr.parse::<Ipv6Addr>().is_err() {
                return Err("has an invalid prefix");
            }
            Ok(bits >= 8)
        }
    }
}

fn is_proto(p: &str) -> bool {
    matches!(p, "udp" | "udp4" | "udp6") || is_tcp(p)
}

/// Splits a line into tokens like OpenVPN's `parse_line`: whitespace
/// separates tokens, `#`/`;` at the start of a token begin a comment, double
/// quotes group (with `\` escapes), single quotes group literally, and `\`
/// escapes the next character outside single quotes.
fn tokenize(line: &str) -> std::result::Result<Vec<String>, &'static str> {
    let mut tokens = Vec::new();
    let mut chars = line.chars().peekable();
    loop {
        while chars.next_if(|c| matches!(c, ' ' | '\t')).is_some() {}
        let Some(&c) = chars.peek() else { break };
        if c == '#' || c == ';' {
            break;
        }
        let mut token = String::new();
        let mut quoted = false;
        while let Some(&c) = chars.peek() {
            match c {
                ' ' | '\t' => break,
                '"' => {
                    chars.next();
                    quoted = true;
                    loop {
                        match chars.next() {
                            None => return Err("has an unterminated quote"),
                            Some('"') => break,
                            Some('\\') => match chars.next() {
                                Some(e) => token.push(e),
                                None => return Err("ends with a backslash"),
                            },
                            Some(o) => token.push(o),
                        }
                    }
                }
                '\'' => {
                    chars.next();
                    quoted = true;
                    loop {
                        match chars.next() {
                            None => return Err("has an unterminated quote"),
                            Some('\'') => break,
                            Some(o) => token.push(o),
                        }
                    }
                }
                '\\' => {
                    chars.next();
                    match chars.next() {
                        Some(e) => token.push(e),
                        None => return Err("ends with a backslash"),
                    }
                }
                _ => {
                    chars.next();
                    token.push(c);
                }
            }
        }
        if token.is_empty() && quoted && tokens.is_empty() {
            return Err("has an empty directive name");
        }
        tokens.push(token);
    }
    Ok(tokens)
}

fn invalid(msg: impl Into<String>) -> Error {
    Error::InvalidInput(msg.into())
}

/// `line N: <directive> <msg>`. The directive is only shown if it looks like
/// an option name, so no other file content can leak into the message.
fn line_err(n: usize, directive: Option<&str>, msg: &str) -> Error {
    let shown = directive.filter(|d| {
        (1..=40).contains(&d.len())
            && d.bytes().all(|b| {
                b.is_ascii_lowercase()
                    || b.is_ascii_digit()
                    || matches!(b, b'-' | b'<' | b'>' | b'/')
            })
    });
    match shown {
        Some(d) => invalid(format!("line {n}: {d} {msg}")),
        None if directive.is_some() => invalid(format!("line {n}: directive {msg}")),
        None => invalid(format!("line {n}: {msg}")),
    }
}

/// Proxy host check: an IP literal, or a DNS name of at most 253 characters
/// from `[A-Za-z0-9.-]` (not starting with `-` or `.`).
pub(crate) fn valid_host(host: &str) -> bool {
    if host.parse::<IpAddr>().is_ok() {
        return true;
    }
    (1..=253).contains(&host.len())
        && !host.starts_with(['-', '.'])
        && host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
}
