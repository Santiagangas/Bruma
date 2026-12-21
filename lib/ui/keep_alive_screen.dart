import 'package:flutter/material.dart';

import '../services/tracker.dart';
import '../settings.dart';
import 'icons.dart';
import 'permissions_screen.dart';
import 'theme.dart';
import 'widgets.dart';

/// "Mantener Bruma activa": the phone settings that stop Android (and the
/// phone maker's battery manager and memory cleaner) from closing Bruma
/// during a session. Each step shows whether it is done, where the phone
/// can tell.
class KeepAliveScreen extends StatefulWidget {
  const KeepAliveScreen(
      {super.key, required this.tracker, required this.settings});
  final NativeTracker tracker;
  final Settings settings;

  static Route<void> route(NativeTracker tracker, Settings settings) =>
      MaterialPageRoute(
          builder: (_) => KeepAliveScreen(tracker: tracker, settings: settings));

  @override
  State<KeepAliveScreen> createState() => _KeepAliveScreenState();
}

class _KeepAliveScreenState extends State<KeepAliveScreen>
    with WidgetsBindingObserver {
  KeepAliveStatus? _status;

  /// Steps the phone cannot check, marked done by the user.
  final Set<String> _ticked = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Back from a settings screen: see what changed.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    try {
      final s = await widget.tracker.keepAlive();
      if (mounted) setState(() => _status = s);
    } catch (_) {}
  }

  Future<void> _open(String which, {String? tick}) async {
    final ok = await widget.tracker.openSetting(which);
    if (tick != null) setState(() => _ticked.add(tick));
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Este teléfono no tiene esa pantalla; búscala en Ajustes.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = _status;
    final g = _BrandGuide.of(st?.brand ?? '');

    Widget step(int n, String title, String body,
        {required bool? done, String? action, VoidCallback? onTap}) {
      final ok = done == true;
      return Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(
          color: Br.surface,
          borderRadius: BorderRadius.circular(16),
          border: ok ? null : Border.all(color: Br.outline),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: ok ? Br.green : Colors.transparent,
              shape: BoxShape.circle,
              border: ok ? null : Border.all(color: Br.greenDeep, width: 1.5),
            ),
            alignment: Alignment.center,
            child: ok
                ? const BrIcon('<path d="m6 12 4 4 8-8"/>',
                    size: 16, color: Br.bg, stroke: 2.4)
                : Text('$n',
                    style: BrText.ui(13,
                        weight: FontWeight.w800, color: Br.green)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: BrText.ui(14, weight: FontWeight.w700)),
              const SizedBox(height: 3),
              Text(body,
                  style: BrText.ui(12, color: Br.textMuted, height: 1.45)),
              if (action != null && !ok) ...[
                const SizedBox(height: 8),
                PrimaryButton(action,
                    onPressed: onTap,
                    height: 40,
                    radius: 12,
                    fontSize: 13,
                    expand: false),
              ],
            ]),
          ),
        ]),
      );
    }

    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 28),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Transform.translate(
                  offset: const Offset(-10, 0), child: const BackArrow()),
            ),
            const SizedBox(height: 14),
            Text('Mantener Bruma activa', style: BrText.display(28, height: 1.15)),
            const SizedBox(height: 12),
            Text(
                'Durante una exploración, Bruma graba en un proceso aparte que '
                'sigue aunque abras otras apps, apagues la pantalla o cierres '
                'la app. Pero ${g.phones} '
                'cierran las apps en segundo plano para ahorrar batería. Estos '
                'ajustes lo evitan; solo hay que hacerlos una vez.',
                style: BrText.ui(15, color: Br.textCalm, height: 1.5)),
            const SizedBox(height: 22),
            step(1, 'Batería sin restricciones',
                g.battery,
                done: st?.battery,
                action: 'Quitar restricción',
                onTap: () => _open('battery')),
            const SizedBox(height: 12),
            step(2, 'Ubicación “Permitir todo el tiempo”',
                'Necesaria para que Bruma pueda volver a grabar sola si el teléfono la cerró.',
                done: st?.background,
                action: 'Configurar ubicación',
                onTap: () async {
                  await Navigator.of(context).push(
                      PermissionsScreen.route(widget.settings, fromProfile: true));
                  await _refresh();
                }),
            const SizedBox(height: 12),
            step(
                3,
                g.autostartTitle,
                g.autostart,
                done: _ticked.contains('autostart') ? true : null,
                action: 'Abrir ajustes',
                onTap: () => _open('autostart', tick: 'autostart')),
            const SizedBox(height: 12),
            step(
                4,
                g.lockTitle,
                '${g.lock} Así “limpiar todo” y el limpiador de memoria no la cierran.',
                done: _ticked.contains('lock') ? true : null,
                action: 'Ya la bloqueé',
                onTap: () => setState(() => _ticked.add('lock'))),
            const SizedBox(height: 12),
            step(5, 'Notificación de exploración',
                'La notificación fija “Bruma está explorando” es la que mantiene viva la grabación.',
                done: st?.notifications,
                action: 'Permitir notificaciones',
                onTap: () => _open('notifications')),
            const SizedBox(height: 18),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const BrIcon(BrIcons.info, size: 16, color: Br.textMuted),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                    'Si aun así el teléfono la cierra, al volver Bruma retoma la sesión y une '
                    'el tramo perdido con una línea recta si es corto (hasta 500 m).',
                    style: BrText.ui(12, color: Br.textMuted, height: 1.4)),
              ),
            ]),
          ],
        ),
      ),
    );
  }
}

/// The words of each phone maker's settings, so the steps can be followed
/// as they appear on screen.
class _BrandGuide {
  const _BrandGuide({
    required this.phones,
    required this.battery,
    required this.autostartTitle,
    required this.autostart,
    required this.lockTitle,
    required this.lock,
  });

  /// "los teléfonos TECNO", for the introduction.
  final String phones;
  final String battery;
  final String autostartTitle;
  final String autostart;
  final String lockTitle;
  final String lock;

  /// [brand] is Android's manufacturer name, in lower case.
  static _BrandGuide of(String brand) {
    bool any(List<String> names) => names.any(brand.contains);
    if (any(['tecno', 'infinix', 'itel'])) return _tecno;
    if (any(['oppo', 'realme', 'oneplus'])) return _oppo;
    if (any(['xiaomi', 'redmi', 'poco'])) return _xiaomi;
    if (brand.contains('samsung')) return _samsung;
    return _other;
  }

  static const _allow = 'Que Android no la duerma. Elige “Permitir” en la ventana.';

  static const _tecno = _BrandGuide(
    phones: 'los teléfonos TECNO',
    battery: _allow,
    autostartTitle: 'Inicio automático y actividad en segundo plano',
    autostart: 'En Phone Master → Inicio automático, activa Bruma. En Ajustes → '
        'Batería → Bruma, permite la actividad en segundo plano.',
    lockTitle: 'Bloquear Bruma en recientes',
    lock: 'Abre la vista de apps recientes y desliza hacia abajo sobre Bruma '
        '(o toca el candado).',
  );

  static const _oppo = _BrandGuide(
    phones: 'los teléfonos OPPO, realme y OnePlus',
    battery: _allow,
    autostartTitle: 'Actividad en segundo plano e inicio automático',
    autostart: 'En Ajustes → Apps → Bruma → Uso de batería, activa “Permitir '
        'actividad en segundo plano”, “Permitir actividad en primer plano” y '
        '“Permitir inicio automático”.',
    lockTitle: 'Bloquear Bruma en recientes',
    lock: 'Abre la vista de apps recientes, toca los tres puntos (⋮) sobre '
        'Bruma y elige “Bloquear”.',
  );

  static const _xiaomi = _BrandGuide(
    phones: 'los teléfonos Xiaomi, Redmi y POCO',
    battery: 'Que Android no la duerma. Elige “Permitir” en la ventana; luego, '
        'en Ajustes → Apps → Bruma → Ahorro de batería, elige “Sin restricciones”.',
    autostartTitle: 'Inicio automático',
    autostart: 'En Ajustes → Apps → Administrar apps → Bruma, activa “Inicio '
        'automático”.',
    lockTitle: 'Bloquear Bruma en recientes',
    lock: 'Abre la vista de apps recientes, mantén presionada Bruma y toca el '
        'candado.',
  );

  static const _samsung = _BrandGuide(
    phones: 'los teléfonos Samsung',
    battery: 'Que Android no la duerma. Elige “Permitir” en la ventana; luego, '
        'en Ajustes → Apps → Bruma → Batería, elige “Sin restricciones”.',
    autostartTitle: 'Fuera de las apps en suspensión',
    autostart: 'En Ajustes → Batería → Límites de uso en segundo plano, '
        'comprueba que Bruma no esté en “Apps en suspensión” ni en “Apps en '
        'suspensión profunda” (si quieres, agrégala a “Apps que nunca se '
        'suspenden”).',
    lockTitle: 'Mantener Bruma abierta',
    lock: 'Abre la vista de apps recientes, toca el ícono de Bruma arriba de su '
        'ventana y elige “Mantener abierta”.',
  );

  static const _other = _BrandGuide(
    phones: 'muchos teléfonos',
    battery: _allow,
    autostartTitle: 'Inicio automático',
    autostart: 'En el gestor de apps o de batería del teléfono, permite que '
        'Bruma se inicie sola y funcione en segundo plano.',
    lockTitle: 'Bloquear Bruma en recientes',
    lock: 'Si tu teléfono permite bloquear apps en la vista de recientes '
        '(candado o menú de la app), bloquea Bruma.',
  );
}
