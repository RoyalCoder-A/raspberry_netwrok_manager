//! Wi-Fi provisioning over BLE: the WifiCommand / WifiResult protocol.
//!
//! Everything here is plain, platform-independent code (no BlueZ types), so
//! it compiles and is checked on every platform:
//!
//! - [`CommandBuffer`]: reassembles offset writes into one JSON command.
//! - [`parse_command`]: JSON → [`Command`].
//! - [`paginate`]: splits a list into result pages of ≤ [`MAX_RESULT_LEN`] bytes.
//! - [`single_result`]: one-page result (free/unfree) of ≤ [`MAX_RESULT_LEN`] bytes.
//! - [`execute`]: runs a command against the [`WifiService`].
//! - [`CommandStates`]: per-device buffer, in-flight command and last result.
//!
//! The command buffer may hold a Wi-Fi password, so it never prints its
//! content (`Debug` is redacted) and is wiped when cleared or dropped.

use std::{collections::HashMap, fmt};

use rpi_netmgr_core::{
    Error,
    wifi::{ConnectRequest, ConnectTask, InterfaceStatus, Operation, WifiService},
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{InvalidOffset, slice_at_offset};

/// Max size of one reassembled command, in bytes.
pub const MAX_COMMAND_LEN: usize = 512;
/// Max size of one serialized result (one page), in bytes.
pub const MAX_RESULT_LEN: usize = 512;
/// Max pages kept for one paged result. Longer lists are truncated (scan
/// lists are sorted strongest first, so the weakest networks are dropped).
pub const MAX_PAGES: usize = 128;
/// Max devices with command state at once (memory bound).
pub const MAX_DEVICES: usize = 16;

// ---------------------------------------------------------------------------
// Ops and error codes
// ---------------------------------------------------------------------------

/// A command name. JSON: `"status"` | `"scan"` | `"connect"` | `"free"` |
/// `"unfree"` | `"page"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Op {
    Status,
    Scan,
    Connect,
    Free,
    Unfree,
    Page,
}

impl Op {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Status => "status",
            Self::Scan => "scan",
            Self::Connect => "connect",
            Self::Free => "free",
            Self::Unfree => "unfree",
            Self::Page => "page",
        }
    }

    fn parse(s: &str) -> Option<Self> {
        match s {
            "status" => Some(Self::Status),
            "scan" => Some(Self::Scan),
            "connect" => Some(Self::Connect),
            "free" => Some(Self::Free),
            "unfree" => Some(Self::Unfree),
            "page" => Some(Self::Page),
            _ => None,
        }
    }
}

/// Error code in a failed result (`"error"` field).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    InvalidInput,
    NotFound,
    Busy,
    /// The request conflicts with the current state (free: no other
    /// connected interface).
    Conflict,
    Unavailable,
    Unauthorized,
    BadCommand,
    TooLarge,
}

impl From<&Error> for ErrorCode {
    fn from(err: &Error) -> Self {
        match err {
            Error::InvalidInput(_) => Self::InvalidInput,
            Error::NotFound(_) => Self::NotFound,
            Error::Busy(_) => Self::Busy,
            Error::Conflict(_) => Self::Conflict,
            Error::Unavailable(_) | Error::Command(_) => Self::Unavailable,
            Error::Unauthorized => Self::Unauthorized,
        }
    }
}

// ---------------------------------------------------------------------------
// Reassembly
// ---------------------------------------------------------------------------

/// What a write to the command buffer produced.
pub enum Feed {
    /// More data is needed (the JSON object isn't complete yet).
    Incomplete,
    /// The rest of a rejected write; ignored until the next offset-0 write.
    Discarded,
    /// The buffer held a complete JSON object; the buffer is now empty.
    Complete(serde_json::Map<String, Value>),
    /// The command was rejected; the buffer is now empty.
    Rejected(ErrorCode),
}

/// Reassembles (long) GATT writes into one JSON object.
///
/// - `offset == 0` starts a new command (drops what was buffered);
/// - `offset == len` appends;
/// - any other offset is [`InvalidOffset`].
///
/// Once the buffer parses as a complete JSON object it is returned and the
/// buffer is cleared. More than [`MAX_COMMAND_LEN`] bytes → `too_large`;
/// invalid JSON or a non-object → `bad_command`. After a rejection, the rest
/// of that write (offset > 0) is discarded.
pub struct CommandBuffer {
    buf: Vec<u8>,
    discarding: bool,
}

impl Default for CommandBuffer {
    fn default() -> Self {
        Self {
            // Never grows past this, so no reallocation leaves copies behind.
            buf: Vec::with_capacity(MAX_COMMAND_LEN),
            discarding: false,
        }
    }
}

impl fmt::Debug for CommandBuffer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CommandBuffer")
            .field("len", &self.buf.len())
            .field("discarding", &self.discarding)
            .finish_non_exhaustive()
    }
}

impl Drop for CommandBuffer {
    fn drop(&mut self) {
        self.clear();
    }
}

impl CommandBuffer {
    /// Wipes (best effort) and empties the buffer.
    pub fn clear(&mut self) {
        self.buf.fill(0);
        std::hint::black_box(&mut self.buf);
        self.buf.clear();
    }

    pub fn write(&mut self, offset: u16, data: &[u8]) -> Result<Feed, InvalidOffset> {
        let offset = usize::from(offset);
        if offset == 0 {
            self.clear();
            self.discarding = false;
        } else if self.discarding {
            return Ok(Feed::Discarded);
        } else if offset != self.buf.len() {
            return Err(InvalidOffset);
        }

        if self.buf.len() + data.len() > MAX_COMMAND_LEN {
            return Ok(self.reject(ErrorCode::TooLarge));
        }
        self.buf.extend_from_slice(data);

        match serde_json::from_slice::<Value>(&self.buf) {
            Ok(Value::Object(map)) => {
                self.clear();
                Ok(Feed::Complete(map))
            }
            Ok(_) => Ok(self.reject(ErrorCode::BadCommand)),
            Err(e) if e.is_eof() => Ok(Feed::Incomplete),
            Err(_) => Ok(self.reject(ErrorCode::BadCommand)),
        }
    }

    fn reject(&mut self, code: ErrorCode) -> Feed {
        self.clear();
        self.discarding = true;
        Feed::Rejected(code)
    }
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

/// A command that runs asynchronously against the [`WifiService`].
/// `Debug` doesn't show the password ([`ConnectRequest`] redacts it).
#[derive(Debug)]
pub enum AsyncCommand {
    Status,
    Scan {
        iface: String,
    },
    Connect {
        iface: String,
        request: ConnectRequest,
    },
    Free {
        iface: String,
    },
    Unfree {
        iface: String,
    },
}

impl AsyncCommand {
    pub fn op(&self) -> Op {
        match self {
            Self::Status => Op::Status,
            Self::Scan { .. } => Op::Scan,
            Self::Connect { .. } => Op::Connect,
            Self::Free { .. } => Op::Free,
            Self::Unfree { .. } => Op::Unfree,
        }
    }
}

/// A parsed command.
#[derive(Debug)]
pub enum Command {
    Run(AsyncCommand),
    /// `{"op":"page","page":n}`: page `n` of the last paged result.
    Page(usize),
}

impl Command {
    pub fn op(&self) -> Op {
        match self {
            Self::Run(cmd) => cmd.op(),
            Self::Page(_) => Op::Page,
        }
    }
}

/// Wire form. Holds the raw password, so it deliberately has no `Debug`.
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum RawCommand {
    Status,
    Scan {
        iface: String,
    },
    Connect {
        iface: String,
        ssid: String,
        #[serde(default)]
        password: Option<String>,
    },
    Free {
        iface: String,
    },
    Unfree {
        iface: String,
    },
    Page {
        page: u32,
    },
}

/// A rejected command: the op (if it was known) and why.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rejection {
    pub op: Option<Op>,
    pub code: ErrorCode,
}

/// Parses a complete JSON command object.
///
/// Unknown or missing `op`, missing or mistyped fields → `bad_command`;
/// a connect with an invalid SSID or password → `invalid_input` (validated
/// like the HTTP API: `password` is `null`/absent for open networks, else
/// 8–63 printable ASCII or 64 hex characters).
pub fn parse_command(map: serde_json::Map<String, Value>) -> Result<Command, Rejection> {
    let op = map.get("op").and_then(Value::as_str).and_then(Op::parse);
    let Some(op) = op else {
        return Err(Rejection {
            op: None,
            code: ErrorCode::BadCommand,
        });
    };
    let raw: RawCommand = serde_json::from_value(Value::Object(map)).map_err(|_| Rejection {
        op: Some(op),
        code: ErrorCode::BadCommand,
    })?;
    Ok(match raw {
        RawCommand::Status => Command::Run(AsyncCommand::Status),
        RawCommand::Scan { iface } => Command::Run(AsyncCommand::Scan { iface }),
        RawCommand::Connect {
            iface,
            ssid,
            password,
        } => {
            let request = ConnectRequest::new(ssid, password).map_err(|e| Rejection {
                op: Some(op),
                code: ErrorCode::from(&e),
            })?;
            Command::Run(AsyncCommand::Connect { iface, request })
        }
        RawCommand::Free { iface } => Command::Run(AsyncCommand::Free { iface }),
        RawCommand::Unfree { iface } => Command::Run(AsyncCommand::Unfree { iface }),
        RawCommand::Page { page } => Command::Page(page as usize),
    })
}

// ---------------------------------------------------------------------------
// Results
// ---------------------------------------------------------------------------

#[derive(Serialize)]
struct ErrorResult {
    op: Option<Op>,
    ok: bool,
    error: ErrorCode,
}

#[derive(Serialize)]
struct PendingResult {
    op: Op,
    ok: bool,
    pending: bool,
}

#[derive(Serialize)]
struct PageResult<'a, T: Serialize> {
    op: Op,
    ok: bool,
    page: usize,
    pages: usize,
    data: &'a T,
}

#[derive(Serialize)]
struct ConnectData<'a> {
    operation: &'a Operation,
}

fn to_bytes(value: &impl Serialize) -> Vec<u8> {
    // Serializing these plain structs can't fail.
    serde_json::to_vec(value).expect("result serialization")
}

/// `{"op":<op|null>,"ok":false,"error":<code>}`
pub fn error_result(op: Option<Op>, code: ErrorCode) -> Vec<u8> {
    to_bytes(&ErrorResult {
        op,
        ok: false,
        error: code,
    })
}

/// `{"op":<op>,"ok":true,"pending":true}`
pub fn pending_result(op: Op) -> Vec<u8> {
    to_bytes(&PendingResult {
        op,
        ok: true,
        pending: true,
    })
}

/// `{"op":"connect","ok":true,"page":0,"pages":1,"data":{"operation":{…}}}`
pub fn connect_result(operation: &Operation) -> Vec<u8> {
    to_bytes(&PageResult {
        op: Op::Connect,
        ok: true,
        page: 0,
        pages: 1,
        data: &ConnectData { operation },
    })
}

/// `{"op":<op>,"ok":true,"page":0,"pages":1,"data":{"interface":{…}}}` for
/// free/unfree, at most [`MAX_RESULT_LEN`] bytes.
///
/// Worst case unsanitized (15-byte name, 32-byte SSID of control characters
/// escaped as `\u00XX`, an operation whose 32-byte SSID is all `"`/`\`,
/// longest enum values, `"free":false`) is 533 bytes. So, like
/// [`paginate`], if it doesn't fit, control characters are replaced with
/// U+FFFD (≤ 96 bytes for the SSID, ≤ 437 bytes in total); if it still
/// doesn't fit, the result is `too_large`.
pub fn interface_result(op: Op, status: &InterfaceStatus) -> Result<Vec<u8>, ErrorCode> {
    let interface = serde_json::to_value(status).map_err(|_| ErrorCode::Unavailable)?;
    let mut data = Value::Object(serde_json::Map::from_iter([(
        "interface".to_owned(),
        interface,
    )]));
    single_result(op, &mut data)
}

/// `{"op":<op>,"ok":true,"page":0,"pages":1,"data":<data>}`, at most
/// [`MAX_RESULT_LEN`] bytes. Too long → `data` is sanitized (see
/// [`paginate`]); still too long → `too_large`.
pub fn single_result(op: Op, data: &mut Value) -> Result<Vec<u8>, ErrorCode> {
    let page = |data: &Value| {
        to_bytes(&PageResult {
            op,
            ok: true,
            page: 0,
            pages: 1,
            data,
        })
    };
    let mut bytes = page(data);
    if bytes.len() > MAX_RESULT_LEN {
        sanitize(data);
        bytes = page(data);
        if bytes.len() > MAX_RESULT_LEN {
            return Err(ErrorCode::TooLarge);
        }
    }
    Ok(bytes)
}

/// Splits `items` into pages `{"op","ok":true,"page":i,"pages":n,"data":[…]}`
/// of at most [`MAX_RESULT_LEN`] bytes each, greedily and in order. An empty
/// list gives one page with `"data":[]`.
///
/// An item that doesn't fit on a page by itself has the control characters
/// in its strings replaced with U+FFFD (they serialize as 6-byte `\uXXXX`
/// escapes); if it still doesn't fit, the result is `too_large`. At most
/// [`MAX_PAGES`] pages are returned (the rest is dropped).
pub fn paginate(op: Op, items: Vec<Value>) -> Result<Vec<Vec<u8>>, ErrorCode> {
    // The envelope with the largest page numbers possible (pages ≤ items).
    let n = items.len().max(1);
    let overhead = to_bytes(&PageResult {
        op,
        ok: true,
        page: n,
        pages: n,
        data: &[0u8; 0],
    })
    .len();
    let budget = MAX_RESULT_LEN.saturating_sub(overhead);

    let mut groups: Vec<Vec<Value>> = vec![Vec::new()];
    let mut used = 0;
    for mut item in items {
        let mut len = to_bytes(&item).len();
        if len > budget {
            sanitize(&mut item);
            len = to_bytes(&item).len();
            if len > budget {
                return Err(ErrorCode::TooLarge);
            }
        }
        let current = groups.last_mut().expect("never empty");
        let sep = usize::from(!current.is_empty());
        if used + sep + len <= budget {
            current.push(item);
            used += sep + len;
        } else {
            if groups.len() == MAX_PAGES {
                break;
            }
            groups.push(vec![item]);
            used = len;
        }
    }

    let pages = groups.len();
    Ok(groups
        .iter()
        .enumerate()
        .map(|(page, data)| {
            to_bytes(&PageResult {
                op,
                ok: true,
                page,
                pages,
                data,
            })
        })
        .collect())
}

/// Replaces control characters in every string of `value` with U+FFFD.
fn sanitize(value: &mut Value) {
    match value {
        Value::String(s) if s.chars().any(char::is_control) => {
            *s = s
                .chars()
                .map(|c| if c.is_control() { '\u{FFFD}' } else { c })
                .collect();
        }
        Value::Array(items) => items.iter_mut().for_each(sanitize),
        Value::Object(map) => map.values_mut().for_each(sanitize),
        _ => {}
    }
}

// ---------------------------------------------------------------------------
// Execution
// ---------------------------------------------------------------------------

/// The result of a finished command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// A list result; page 0 becomes the current result, and `page`
    /// commands can read the others.
    Paged(Vec<Vec<u8>>),
    /// A single (unpaged) result.
    Single(Vec<u8>),
}

/// What [`execute`] produced.
pub struct Execution {
    pub outcome: Outcome,
    /// The connect switch to spawn (connect commands only).
    pub task: Option<ConnectTask>,
}

/// Runs `cmd` against `wifi`. A connect only starts the switch; its
/// [`ConnectTask`] is returned for the caller to spawn.
pub async fn execute(wifi: &WifiService, cmd: AsyncCommand) -> Execution {
    let op = cmd.op();
    let fail = |err: &Error| Execution {
        outcome: Outcome::Single(error_result(Some(op), ErrorCode::from(err))),
        task: None,
    };
    let paged = |items: Result<Vec<Value>, serde_json::Error>| {
        let outcome = match items
            .map_err(|_| ErrorCode::Unavailable)
            .and_then(|items| paginate(op, items))
        {
            Ok(pages) => Outcome::Paged(pages),
            Err(code) => Outcome::Single(error_result(Some(op), code)),
        };
        Execution {
            outcome,
            task: None,
        }
    };
    let single = |status: Result<InterfaceStatus, Error>| {
        let result = status
            .map_err(|err| ErrorCode::from(&err))
            .and_then(|status| interface_result(op, &status))
            .unwrap_or_else(|code| error_result(Some(op), code));
        Execution {
            outcome: Outcome::Single(result),
            task: None,
        }
    };
    match cmd {
        AsyncCommand::Status => match wifi.interfaces().await {
            Ok(list) => paged(list.iter().map(serde_json::to_value).collect()),
            Err(err) => fail(&err),
        },
        AsyncCommand::Scan { iface } => match wifi.scan(&iface).await {
            Ok(list) => paged(list.iter().map(serde_json::to_value).collect()),
            Err(err) => fail(&err),
        },
        AsyncCommand::Connect { iface, request } => {
            match wifi.start_connect(&iface, request).await {
                Ok(started) => Execution {
                    outcome: Outcome::Single(connect_result(&started.operation)),
                    task: Some(started.task),
                },
                Err(err) => fail(&err),
            }
        }
        AsyncCommand::Free { iface } => single(wifi.free(&iface).await),
        AsyncCommand::Unfree { iface } => single(wifi.unfree(&iface).await),
    }
}

// ---------------------------------------------------------------------------
// Per-device state
// ---------------------------------------------------------------------------

/// Identifies one in-flight command, so a late result can't land in the
/// state of a device that was cleared (and maybe re-authorized) meanwhile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ticket(u64);

/// What the caller must do after a command write.
#[derive(Debug)]
pub enum WriteAction {
    /// Nothing (more data needed, or the result was set synchronously).
    None,
    /// Run `command` (see [`execute`]), then call [`CommandStates::complete`].
    Run {
        ticket: Ticket,
        command: AsyncCommand,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandWriteError {
    InvalidOffset,
    /// [`MAX_DEVICES`] devices already have command state.
    TooManyDevices,
}

#[derive(Debug, Default)]
struct DeviceState {
    buffer: CommandBuffer,
    /// What WifiResult returns (empty before the first command).
    result: Vec<u8>,
    in_flight: Option<Ticket>,
    /// Pages of the last paged result (status or scan).
    pages: Vec<Vec<u8>>,
}

/// Command buffers and results, per BLE device.
#[derive(Debug, Default)]
pub struct CommandStates {
    devices: HashMap<String, DeviceState>,
    next_ticket: u64,
}

impl CommandStates {
    /// Handles a WifiCommand write from `device`. `may_evict(other)` says
    /// whether another device's state may be dropped to make room (it is
    /// called only when [`MAX_DEVICES`] is reached).
    pub fn write(
        &mut self,
        device: &str,
        offset: u16,
        data: &[u8],
        mut may_evict: impl FnMut(&str) -> bool,
    ) -> Result<WriteAction, CommandWriteError> {
        if !self.devices.contains_key(device) && self.devices.len() >= MAX_DEVICES {
            self.devices.retain(|d, _| !may_evict(d));
            if self.devices.len() >= MAX_DEVICES {
                return Err(CommandWriteError::TooManyDevices);
            }
        }
        let state = self.devices.entry(device.to_owned()).or_default();
        let map = match state.buffer.write(offset, data) {
            Err(InvalidOffset) => return Err(CommandWriteError::InvalidOffset),
            Ok(Feed::Incomplete | Feed::Discarded) => return Ok(WriteAction::None),
            Ok(Feed::Rejected(code)) => {
                state.result = error_result(None, code);
                return Ok(WriteAction::None);
            }
            Ok(Feed::Complete(map)) => map,
        };

        let command = match parse_command(map) {
            Ok(command) => command,
            Err(Rejection { op, code }) => {
                state.result = if state.in_flight.is_some() {
                    error_result(op, ErrorCode::Busy)
                } else {
                    error_result(op, code)
                };
                return Ok(WriteAction::None);
            }
        };
        if state.in_flight.is_some() {
            // One command per device at a time; the pending one's result
            // replaces this when it finishes.
            state.result = error_result(Some(command.op()), ErrorCode::Busy);
            return Ok(WriteAction::None);
        }
        match command {
            Command::Page(n) => {
                state.result = match state.pages.get(n) {
                    Some(page) => page.clone(),
                    None if state.pages.is_empty() => {
                        error_result(Some(Op::Page), ErrorCode::NotFound)
                    }
                    None => error_result(Some(Op::Page), ErrorCode::InvalidInput),
                };
                Ok(WriteAction::None)
            }
            Command::Run(command) => {
                let ticket = Ticket(self.next_ticket);
                self.next_ticket = self.next_ticket.wrapping_add(1);
                state.in_flight = Some(ticket);
                state.result = pending_result(command.op());
                Ok(WriteAction::Run { ticket, command })
            }
        }
    }

    /// Stores the outcome of the command `ticket`. Ignored if the device's
    /// state was cleared since (the ticket no longer matches).
    pub fn complete(&mut self, device: &str, ticket: Ticket, outcome: Outcome) {
        let Some(state) = self.devices.get_mut(device) else {
            return;
        };
        if state.in_flight != Some(ticket) {
            return;
        }
        state.in_flight = None;
        match outcome {
            Outcome::Paged(pages) => {
                state.result = pages.first().cloned().unwrap_or_default();
                state.pages = pages;
            }
            Outcome::Single(result) => state.result = result,
        }
    }

    /// The device's current result from `offset` (long read). Empty before
    /// the first command.
    pub fn read(&self, device: &str, offset: u16) -> Result<Vec<u8>, InvalidOffset> {
        let result = self.devices.get(device).map_or(&[][..], |s| &s.result);
        slice_at_offset(result, offset)
    }

    /// Drops all state of `device` (buffer wiped, result and pages dropped,
    /// in-flight result discarded when it arrives).
    pub fn remove(&mut self, device: &str) {
        self.devices.remove(device);
    }
}
