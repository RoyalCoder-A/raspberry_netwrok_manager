import 'dart:collection';

import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/hotspot.dart';
import '../../models/network.dart';
import '../../models/route.dart';
import '../../models/vpn.dart';
import 'routes_controller.dart';
import 'routes_section.dart' show routeStatusBadge;

/// Default DNS server offered for Internet routes of hotspots / this Pi.
const String defaultRouteDns = '1.1.1.1';

/// What the edit page's pickers offer, from the dashboard's data at the
/// time the page opens.
@immutable
class RoutePickerData {
  const RoutePickerData({
    required this.interfaces,
    required this.vpns,
    required this.hotspots,
  });

  /// The Pi's Wi-Fi and Ethernet interfaces.
  final List<NetInterface> interfaces;
  final List<VpnConfig> vpns;

  /// Configured hotspots (on or off).
  final List<Hotspot> hotspots;

  bool _isHotspot(String iface) => hotspots.any((h) => h.interface == iface);

  /// Interfaces without a configured hotspot: their local network.
  List<NetInterface> get localNetworks =>
      interfaces.where((i) => !_isHotspot(i.name)).toList();

  /// Uplinks for "via": Wi-Fi / Ethernet interfaces that don't run a
  /// hotspot (tunnel devices never show up in the interface list).
  List<NetInterface> get uplinks => interfaces
      .where(
        (i) =>
            !hotspots.any((h) => h.interface == i.name && h.enabled) &&
            !i.name.startsWith('rvpn'),
      )
      .toList();

  String? vpnName(int id) {
    for (final v in vpns) {
      if (v.id == id) return v.name;
    }
    return null;
  }
}

/// Adds a route ([route] null) or edits one: name, sources, destinations,
/// where the traffic goes, the kill switch and the DNS server. Edit mode
/// can also delete the route.
class RouteEditPage extends StatefulWidget {
  const RouteEditPage({
    super.key,
    required this.controller,
    required this.data,
    this.route,
  });

  final RoutesController controller;
  final RoutePickerData data;

  /// The route to edit, or null to add one.
  final PolicyRoute? route;

  @override
  State<RouteEditPage> createState() => _RouteEditPageState();
}

class _RouteEditPageState extends State<RouteEditPage> {
  final _name = TextEditingController();
  final _srcCidr = TextEditingController();
  final _dstCidr = TextEditingController();
  final _dns = TextEditingController();

  // Insertion order is the order sent to the Pi.
  final LinkedHashSet<RouteSource> _sources = LinkedHashSet();
  final LinkedHashSet<RouteDestination> _dests = LinkedHashSet();
  RouteVia? _via;
  bool _killSwitch = true;
  bool _enabled = true;

  bool _saving = false;
  String? _error;
  final Map<String, String> _fieldErrors = {};

  bool get _isAdd => widget.route == null;

  @override
  void initState() {
    super.initState();
    final r = widget.route;
    if (r == null) return;
    _name.text = r.name;
    _sources.addAll(r.sources);
    _dests.addAll(r.destinations);
    _via = r.via;
    _killSwitch = r.killSwitch;
    _enabled = r.enabled;
    _dns.text = r.dns ?? '';
    // A route that already offered DNS keeps its choice (an empty field
    // was cleared on purpose); otherwise the pre-fill rules apply.
    _dnsEdited = _dnsRelevant;
    _syncDnsPrefill();
  }

  /// Whether the user typed in the DNS field (or the edited route already
  /// had a DNS choice): then the field is never pre-filled or cleared.
  bool _dnsEdited = false;

  /// Pre-fills [defaultRouteDns] for hotspot sources, and takes the
  /// pre-fill back when they're gone. Not for This Pi: redirecting the Pi's
  /// own DNS through the route is opt-in.
  void _syncDnsPrefill() {
    if (_dnsEdited) return;
    final hotspotSource = _sources.any(
      (s) => s is AllHotspotsSource || s is HotspotSource,
    );
    if (hotspotSource && _dns.text.isEmpty) {
      _dns.text = defaultRouteDns;
    } else if (!hotspotSource && _dns.text == defaultRouteDns) {
      _dns.clear();
    }
  }

  @override
  void dispose() {
    for (final t in [_name, _srcCidr, _dstCidr, _dns]) {
      t.dispose();
    }
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Derived state

  bool get _thisPi => _sources.contains(const ThisPiSource());

  bool get _isBlock => _via is BlockVia;

  /// DNS applies to Internet routes of hotspot or this Pi sources.
  bool get _dnsRelevant =>
      _dests.contains(const InternetDestination()) &&
      _sources.any(
        (s) =>
            s is ThisPiSource || s is AllHotspotsSource || s is HotspotSource,
      );

  /// Non-CIDR source options: the fixed aliases, configured hotspots,
  /// local networks, and whatever the edited route already has.
  List<RouteSource> get _sourceOptions {
    final d = widget.data;
    final options = <RouteSource>[
      const ThisPiSource(),
      const AllHotspotsSource(),
      for (final h in d.hotspots) HotspotSource(h.interface),
      for (final i in d.localNetworks) LocalNetworkSource(i.name),
    ];
    for (final s in widget.route?.sources ?? const <RouteSource>[]) {
      if (s is! CidrSource && !options.contains(s)) options.add(s);
    }
    return options;
  }

  List<RouteDestination> get _destOptions {
    final d = widget.data;
    final options = <RouteDestination>[
      const InternetDestination(),
      // No hotspot destination: hotspot clients can't be reached from
      // other networks (NetworkManager's hotspot firewall).
      for (final i in d.localNetworks) LocalNetworkDestination(i.name),
    ];
    for (final x in widget.route?.destinations ?? const <RouteDestination>[]) {
      if (x is! CidrDestination && !options.contains(x)) options.add(x);
    }
    return options;
  }

  /// "Via" options with their labels: VPNs, uplinks, Block, plus the edited
  /// route's target when it's gone (so the dropdown can show it).
  List<(RouteVia, String)> get _viaOptions {
    final d = widget.data;
    final options = <(RouteVia, String)>[
      for (final v in d.vpns) (VpnVia(v.id), 'VPN ${v.name}'),
      for (final i in d.uplinks)
        (
          InterfaceVia(i.name),
          '${i.name} · ${i.kind == InterfaceKind.wifi ? 'Wi-Fi' : 'Ethernet'}',
        ),
      (const BlockVia(), 'Block'),
    ];
    final current = widget.route?.via;
    if (current != null && !options.any((o) => o.$1 == current)) {
      options.insert(0, (current, '${current.label(d.vpnName)} (unavailable)'));
    }
    return options;
  }

  // ---------------------------------------------------------------------------
  // Editing

  void _toggleSource(RouteSource s) {
    setState(() {
      _fieldErrors.remove('sources');
      if (_sources.remove(s)) {
        _syncDnsPrefill();
        return;
      }
      if (s is ThisPiSource) {
        // This Pi lives in another chain on the Pi: never mixed.
        _sources.clear();
      } else {
        _sources.remove(const ThisPiSource());
        if (_sources.length >= maxRouteEntries) {
          _fieldErrors['sources'] = 'At most $maxRouteEntries sources.';
          _syncDnsPrefill();
          return;
        }
      }
      _sources.add(s);
      _syncDnsPrefill();
    });
  }

  void _toggleDest(RouteDestination x) {
    setState(() {
      _fieldErrors.remove('dests');
      if (_dests.remove(x)) return;
      if (_dests.length >= maxRouteEntries) {
        _fieldErrors['dests'] = 'At most $maxRouteEntries destinations.';
        return;
      }
      _dests.add(x);
    });
  }

  /// Adds the source CIDR field's text. Returns false (with an error) when
  /// it's invalid.
  bool _addSourceCidr() {
    final (:cidr, :error) = parseRouteCidr(_srcCidr.text);
    String? e = error;
    if (cidr != null) {
      final s = CidrSource(cidr);
      final withoutPi = _sources.where((x) => x is! ThisPiSource).length;
      if (_sources.contains(s)) {
        e = 'Already added.';
      } else if (withoutPi >= maxRouteEntries) {
        e = 'At most $maxRouteEntries sources.';
      } else {
        _sources.remove(const ThisPiSource());
        _sources.add(s);
        _srcCidr.clear();
      }
    }
    setState(() {
      _fieldErrors.remove('sources');
      if (e == null) {
        _fieldErrors.remove('srcCidr');
      } else {
        _fieldErrors['srcCidr'] = e;
      }
    });
    return e == null;
  }

  bool _addDestCidr() {
    final (:cidr, :error) = parseRouteCidr(_dstCidr.text);
    String? e = error;
    if (cidr != null) {
      final x = CidrDestination(cidr);
      if (_dests.contains(x)) {
        e = 'Already added.';
      } else if (_dests.length >= maxRouteEntries) {
        e = 'At most $maxRouteEntries destinations.';
      } else {
        _dests.add(x);
        _dstCidr.clear();
      }
    }
    setState(() {
      _fieldErrors.remove('dests');
      if (e == null) {
        _fieldErrors.remove('dstCidr');
      } else {
        _fieldErrors['dstCidr'] = e;
      }
    });
    return e == null;
  }

  // ---------------------------------------------------------------------------
  // Save / delete

  Future<void> _save() async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _fieldErrors.clear();
      _error = null;
    });
    // Text left in a CIDR field is added (or reported) first.
    var ok = true;
    if (_srcCidr.text.trim().isNotEmpty) ok &= _addSourceCidr();
    if (_dstCidr.text.trim().isNotEmpty) ok &= _addDestCidr();

    final name = _name.text.trim();
    final nameError = validateRouteName(name);
    if (nameError != null) _fieldErrors['name'] = nameError;
    if (_sources.isEmpty) {
      _fieldErrors['sources'] = 'Choose at least one source.';
    }
    if (_dests.isEmpty) {
      _fieldErrors['dests'] = 'Choose at least one destination.';
    }
    final via = _via;
    if (via == null) _fieldErrors['via'] = 'Choose where the traffic goes.';
    String? dns;
    if (_dnsRelevant) {
      final text = _dns.text.trim();
      if (text.isNotEmpty) {
        final dnsError = validateRouteDns(text);
        if (dnsError != null) _fieldErrors['dns'] = dnsError;
        dns = text;
      }
    }
    if (!ok || _fieldErrors.isNotEmpty || via == null) {
      setState(() {});
      return;
    }

    final request = RouteRequest(
      name: name,
      enabled: _enabled,
      sources: List.unmodifiable(_sources),
      destinations: List.unmodifiable(_dests),
      via: via,
      killSwitch: _killSwitch,
      dns: dns,
    );
    setState(() => _saving = true);
    final route = widget.route;
    final result = route == null
        ? await widget.controller.create(request)
        : await widget.controller.update(route.id, request);
    if (!mounted) return;
    if (result.error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _saving = false;
      _error = result.error;
    });
  }

  Future<void> _delete(PolicyRoute route) async {
    final p = KeelPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${route.name}?'),
        content: const Text(
          "The route is removed from the Pi and its traffic follows the Pi's "
          'normal routing (or the next matching route).',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: p.danger,
              foregroundColor: p.onDanger,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await widget.controller.delete(route.id);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  // ---------------------------------------------------------------------------
  // UI

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_isAdd ? 'Add route' : 'Edit route')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.only(bottom: KeelSpace.s8),
          children: _form(context),
        ),
      ),
    );
  }

  List<Widget> _form(BuildContext context) {
    final p = KeelPalette.of(context);
    final route = widget.route;
    final enabled = !_saving;
    final srcCidrs = _sources.whereType<CidrSource>().toList();
    final dstCidrs = _dests.whereType<CidrDestination>().toList();
    final hasLan = _sources.any((s) => s is LocalNetworkSource);
    final viaOptions = _viaOptions;
    return [
      if (route != null)
        _StatusHeader(controller: widget.controller, route: route),
      const KeelOverline('Name'),
      _Pad(
        child: TextField(
          controller: _name,
          enabled: enabled,
          maxLength: 64,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            labelText: 'Name',
            hintText: 'Hotspot via VPN',
            errorText: _fieldErrors['name'],
            counterText: '',
          ),
        ),
      ),

      // Sources.
      const KeelOverline('From'),
      _Pad(
        child: _Chips(
          children: [
            for (final s in _sourceOptions)
              FilterChip(
                label: Text(s.label),
                selected: _sources.contains(s),
                onSelected: enabled ? (_) => _toggleSource(s) : null,
              ),
            for (final s in srcCidrs)
              InputChip(
                label: Text(s.cidr),
                onDeleted: enabled
                    ? () => setState(() => _sources.remove(s))
                    : null,
                deleteButtonTooltipMessage: 'Remove ${s.cidr}',
              ),
          ],
        ),
      ),
      _Pad(
        child: _CidrField(
          controller: _srcCidr,
          enabled: enabled,
          label: 'Custom address or CIDR',
          error: _fieldErrors['srcCidr'],
          onAdd: _addSourceCidr,
        ),
      ),
      if (_fieldErrors['sources'] != null)
        _Pad(child: _ErrorText(_fieldErrors['sources']!)),
      _Pad(
        child: _Muted(
          _thisPi
              ? "This Pi can't be combined with other sources. Make a second "
                    'route for those.'
              : 'This Pi is traffic the Pi itself creates.',
        ),
      ),
      if (hasLan)
        const _Pad(
          child: _Muted(
            'Local network sources only cover devices that use the Pi as '
            'their gateway.',
          ),
        ),

      // Destinations.
      const KeelOverline('To'),
      _Pad(
        child: _Chips(
          children: [
            for (final x in _destOptions)
              FilterChip(
                label: Text(x.label),
                selected: _dests.contains(x),
                onSelected: enabled ? (_) => _toggleDest(x) : null,
              ),
            for (final x in dstCidrs)
              InputChip(
                label: Text(x.cidr),
                onDeleted: enabled
                    ? () => setState(() => _dests.remove(x))
                    : null,
                deleteButtonTooltipMessage: 'Remove ${x.cidr}',
              ),
          ],
        ),
      ),
      _Pad(
        child: _CidrField(
          controller: _dstCidr,
          enabled: enabled,
          label: 'Custom address or CIDR',
          error: _fieldErrors['dstCidr'],
          onAdd: _addDestCidr,
        ),
      ),
      if (_fieldErrors['dests'] != null)
        _Pad(child: _ErrorText(_fieldErrors['dests']!)),
      const _Pad(
        child: _Muted(
          "Internet is every address outside the Pi's own networks. "
          "Hotspot clients can't be reached from other networks.",
        ),
      ),

      // Via.
      const KeelOverline('Via'),
      _Pad(
        child: DropdownButtonFormField<RouteVia>(
          initialValue: _via,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: 'Send the traffic',
            errorText: _fieldErrors['via'],
          ),
          items: [
            for (final (via, label) in viaOptions)
              DropdownMenuItem(
                value: via,
                child: Text(label, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: enabled
              ? (v) => setState(() {
                  _via = v;
                  _fieldErrors.remove('via');
                })
              : null,
        ),
      ),
      if (!_isBlock)
        SwitchListTile(
          title: const Text('Kill switch'),
          subtitle: const Text(
            'Drop the traffic while the VPN or interface is down, instead of '
            "using the Pi's normal routing.",
          ),
          value: _killSwitch,
          onChanged: enabled ? (v) => setState(() => _killSwitch = v) : null,
        ),
      if (_thisPi && (_isBlock || _killSwitch))
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s2,
            KeelSpace.s4,
            0,
          ),
          child: KeelNotice(
            tone: KeelTone.warning,
            title: 'The Pi may lose internet access',
            body: _isBlock
                ? "This blocks the Pi's own traffic to these destinations. "
                      'Its local network and hotspots stay reachable.'
                : "While the target is down, the Pi's own traffic to these "
                      'destinations is dropped. Its local network and '
                      'hotspots stay reachable.',
          ),
        ),
      if (_thisPi && _via is VpnVia)
        const Padding(
          padding: EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s2,
            KeelSpace.s4,
            0,
          ),
          child: KeelNotice(
            tone: KeelTone.warning,
            title: 'The VPN may not reconnect',
            body:
                "In the VPN's config, use an IP address (not a host name) for "
                "remote, and don't use persist-tun. Otherwise the tunnel may "
                'not reconnect while this route blocks traffic.',
          ),
        ),

      // DNS.
      if (_dnsRelevant) ...[
        const KeelOverline('DNS'),
        _Pad(
          child: TextField(
            controller: _dns,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            onChanged: (_) => _dnsEdited = true,
            decoration: InputDecoration(
              labelText: 'DNS server',
              hintText: 'e.g. $defaultRouteDns',
              helperText: "Leave empty to keep using the Pi's DNS.",
              errorText: _fieldErrors['dns'],
            ),
          ),
        ),
        _Pad(
          child: _Muted(
            [
              _thisPi
                  ? "If set, the Pi's own DNS queries go to this server."
                  : "If set, hotspot clients' DNS queries go to this server.",
              'They follow this route.',
            ].join(' '),
          ),
        ),
      ],

      if (_error != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s4,
            KeelSpace.s4,
            0,
          ),
          child: KeelNotice(
            tone: KeelTone.danger,
            title: _isAdd ? "Couldn't add the route" : "Couldn't save",
            body: _error,
          ),
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(
          KeelSpace.s4,
          KeelSpace.s6,
          KeelSpace.s4,
          0,
        ),
        child: FilledButton(
          style: KeelButtonSize.large,
          onPressed: enabled ? _save : null,
          child: _saving
              ? const SizedBox.square(
                  dimension: KeelSize.iconSm,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(_isAdd ? 'Add' : 'Save'),
        ),
      ),
      if (route != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s3,
            KeelSpace.s4,
            0,
          ),
          child: TextButton(
            style: TextButton.styleFrom(foregroundColor: p.danger),
            onPressed: enabled ? () => _delete(route) : null,
            child: const Text('Delete route'),
          ),
        ),
    ];
  }
}

/// Live status of the edited route (follows the controller's polling).
class _StatusHeader extends StatelessWidget {
  const _StatusHeader({required this.controller, required this.route});

  final RoutesController controller;
  final PolicyRoute route;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final r = controller.routes.firstWhere(
          (x) => x.id == route.id,
          orElse: () => route,
        );
        final (tone, label) = routeStatusBadge(r.status);
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s4,
            KeelSpace.s4,
            0,
          ),
          child: Row(
            children: [
              KeelBadge(tone: tone, label: label, showDot: true),
              if (r.detail != null) ...[
                const SizedBox(width: KeelSpace.s3),
                Expanded(
                  child: Text(
                    r.detail!,
                    style: KeelText.bodySm.copyWith(color: p.inkMuted),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// A CIDR text field with an "Add" button.
class _CidrField extends StatelessWidget {
  const _CidrField({
    required this.controller,
    required this.enabled,
    required this.label,
    required this.error,
    required this.onAdd,
  });

  final TextEditingController controller;
  final bool enabled;
  final String label;
  final String? error;
  final bool Function() onAdd;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: KeelSpace.s3),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: TextField(
            controller: controller,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.done,
            onSubmitted: enabled ? (_) => onAdd() : null,
            decoration: InputDecoration(
              labelText: label,
              hintText: '192.168.1.0/24',
              errorText: error,
            ),
          ),
        ),
        const SizedBox(width: KeelSpace.s3),
        Padding(
          padding: const EdgeInsets.only(top: KeelSpace.s1),
          child: OutlinedButton(
            style: KeelButtonSize.small,
            onPressed: enabled ? onAdd : null,
            child: const Text('Add'),
          ),
        ),
      ],
    ),
  );
}

class _Chips extends StatelessWidget {
  const _Chips({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) =>
      Wrap(spacing: KeelSpace.s2, runSpacing: KeelSpace.s2, children: children);
}

class _Pad extends StatelessWidget {
  const _Pad({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
    child: child,
  );
}

class _Muted extends StatelessWidget {
  const _Muted(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: KeelSpace.s2),
    child: Text(
      text,
      style: KeelText.bodySm.copyWith(color: KeelPalette.of(context).inkMuted),
    ),
  );
}

class _ErrorText extends StatelessWidget {
  const _ErrorText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: KeelSpace.s2),
    child: Text(
      text,
      style: KeelText.bodySm.copyWith(color: KeelPalette.of(context).danger),
    ),
  );
}
