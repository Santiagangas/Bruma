import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../geo/timeline_import.dart';
import 'format.dart';
import 'icons.dart';
import 'theme.dart';
import 'widgets.dart';

/// "Trae tus rutas de Google Maps": how to export the Timeline file on the
/// phone, and the button to import it.
class TimelineScreen extends StatefulWidget {
  const TimelineScreen({super.key, required this.state});
  final AppState state;

  static Route<void> route(AppState state) =>
      MaterialPageRoute(builder: (_) => TimelineScreen(state: state));

  @override
  State<TimelineScreen> createState() => _TimelineScreenState();
}

class _TimelineScreenState extends State<TimelineScreen> {
  void _toast(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  Future<void> _openLocation() async {
    final ok = await widget.state.nativeTracker?.openSetting('location') ?? false;
    if (!ok && mounted) _toast('Abre Ajustes → Ubicación en tu teléfono.');
  }

  /// Adds the history of a Timeline file exported by Google Maps. It is
  /// read first and nothing changes until you accept.
  Future<void> _import() async {
    final step = ValueNotifier<(String, double?)>(('Copiando el archivo…', null));
    final nav = Navigator.of(context, rootNavigator: true);
    var open = false;
    void showProgress() {
      open = true;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
          canPop: false,
          child: AlertDialog(
            title: const Text('Historial de Google Maps'),
            content: ValueListenableBuilder(
              valueListenable: step,
              builder: (_, v, _) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(v.$1),
                  const SizedBox(height: 16),
                  LinearProgressIndicator(
                      value: v.$2, color: Br.green, backgroundColor: Br.outline),
                  const SizedBox(height: 16),
                  Text('Con archivos grandes puede tardar varios minutos. No cierres Bruma.',
                      style: BrText.ui(12, color: Br.textMuted, height: 1.4)),
                ],
              ),
            ),
          ),
        ),
      );
    }

    void hideProgress() {
      if (open) nav.pop();
      open = false;
    }

    try {
      final files = await FilePicker.pickFiles(
        type: FileType.any,
        onFileLoading: (status) {
          if (status == FilePickerStatus.picking && !open && mounted) showProgress();
        },
      );
      final path = files.isEmpty ? null : files.first.path;
      if (path == null || !mounted) return;
      step.value = ('Leyendo tus recorridos…', 0);
      if (!open) showProgress();
      final found = await widget.state.readTimelineFile(path,
          onProgress: (p) => step.value = (
                p < .6 ? 'Leyendo tus recorridos…' : 'Despejando la niebla…',
                p
              ));
      hideProgress();
      if (!mounted) return;
      if (found.pointsRead == 0) {
        _toast('El archivo no tiene recorridos.');
        return;
      }
      if (await _confirm(found) != true || !mounted) return;
      step.value = ('Guardando…', null);
      showProgress();
      await widget.state.applyTimeline(found);
      hideProgress();
      if (!mounted) return;
      _toast('Historial de Google Maps añadido.');
      Navigator.of(context).pop();
    } catch (e) {
      hideProgress();
      if (mounted) {
        _toast('No se pudo importar: ${e is FormatException ? e.message : e}');
      }
    } finally {
      hideProgress();
      try {
        // Android hands over a copy of the file, as big as the original.
        await FilePicker.clearTemporaryFiles();
      } catch (_) {}
    }
  }

  Future<bool?> _confirm(TimelineImport t) {
    String day(String? d) => fmtDate(DateTime.parse(d!));
    final km = t.dayMeters.values.fold(0.0, (a, m) => a + m) / 1000;
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('¿Añadir este historial?'),
        content: Text('Del ${day(t.firstDay)} al ${day(t.lastDay)}: '
            '${fmtInt(t.pointsRead)} puntos y ${fmtInt(km)} km, sin contar vuelos.\n\n'
            '${t.newCells == 0 ? 'Todo ese terreno ya está despejado en tu mapa.' : 'Despejará ${fmtInt(t.newCells)} celdas nuevas.'} '
            'Lo que ya tienes en Bruma se conserva. No se puede deshacer: exporta '
            'antes un respaldo si quieres poder volver atrás.'),
        actions: [
          TextAction('Cancelar', onPressed: () => Navigator.pop(ctx, false)),
          TextAction('Añadir', onPressed: () => Navigator.pop(ctx, true)),
        ],
      ),
    );
  }

  Widget _step(int n, String title, String body, {Widget? action}) => Padding(
        padding: const EdgeInsets.only(bottom: 18),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: Br.greenDeep, width: 1.5),
            ),
            alignment: Alignment.center,
            child: Text('$n',
                style: BrText.ui(13, weight: FontWeight.w800, color: Br.green)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const SizedBox(height: 4),
              Text(title, style: BrText.ui(15, weight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(body, style: BrText.ui(13, color: Br.textMuted, height: 1.45)),
              if (action != null) ...[const SizedBox(height: 10), action],
            ]),
          ),
        ]),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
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
              Text('Trae tus rutas de Google Maps',
                  style: BrText.display(28, height: 1.15)),
              const SizedBox(height: 12),
              Text(
                  'Si Google Maps guardaba tus recorridos, puedes despejar en Bruma '
                  'todo lo que ya caminaste. Primero descarga el archivo:',
                  style: BrText.ui(15, color: Br.textCalm, height: 1.5)),
              const SizedBox(height: 24),
              _step(1, 'Abre los ajustes de ubicación',
                  'En tu teléfono: Ajustes (o Configuración) → Ubicación.',
                  action: widget.state.nativeTracker == null
                      ? null
                      : SecondaryButton('Abrir Ubicación',
                          onPressed: _openLocation,
                          height: 44,
                          radius: 14,
                          fontSize: 14,
                          expand: false)),
              _step(2, 'Entra en Rutas',
                  'Toca Servicios de ubicación → Rutas. En algunos teléfonos se llama Cronología.'),
              _step(3, 'Exporta los datos',
                  'Toca “Exportar datos de Rutas”, confirma con tu huella o PIN y guarda '
                  'el archivo, por ejemplo en Descargas. Se llamará Rutas.json o parecido.'),
              _step(4, 'Impórtalo aquí',
                  'Elige ese archivo. Verás un resumen antes de añadir nada, y lo que ya '
                  'tienes en Bruma se conserva.'),
              const SizedBox(height: 4),
              GoogleMapsButton('Elegir archivo de Google Maps', onPressed: _import),
              const SizedBox(height: 18),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const BrIcon(BrIcons.lock, size: 16, color: Br.textMuted),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                      'El archivo se lee en tu teléfono; Bruma no lo sube a ningún '
                      'sitio. Bruma no está afiliada a Google.',
                      style: BrText.ui(12, color: Br.textMuted, height: 1.4)),
                ),
              ]),
            ],
          ),
        ),
      );
}
