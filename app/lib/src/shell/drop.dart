import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// What a section accepts when files are dropped onto the window
/// (requirements 8.3; `ARCHITECTURE.md`, section 10). The drop plugin and the
/// upload itself come in stages 4a and 7b; until then nothing is accepted.
@immutable
final class DropTargetSpec {
  const DropTargetSpec({this.files = false, this.folders = false, this.onDrop});

  /// Nothing can be dropped here.
  static const none = DropTargetSpec();

  final bool files;

  /// Whole folders with their structure.
  final bool folders;

  /// Receives the local paths; the section uploads them into its current
  /// folder (with a confirmation for large amounts).
  final void Function(List<String> paths)? onDrop;

  bool get accepts => (files || folders) && onDrop != null;
}

/// One drop zone around the content of the PC shell: highlights while a
/// drag hovers and passes the paths to [spec]. [dragging] is driven by the
/// drop plugin (stage 4a/7b).
class DropZone extends StatelessWidget {
  const DropZone({
    super.key,
    required this.spec,
    required this.child,
    this.dragging = false,
  });

  final DropTargetSpec spec;
  final bool dragging;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!dragging || !spec.accepts) return child;
    final s = Theme.of(context).colorScheme;
    return Stack(
      children: [
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                color: s.primary.withValues(alpha: 0.08),
                border: Border.all(color: s.primary, width: 2),
                borderRadius: BorderRadius.circular(12),
              ),
              alignment: Alignment.center,
              child: Text(
                MnemosL10n.of(context).dropHint,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
