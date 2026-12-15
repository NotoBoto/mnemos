import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// Taps on the version line (requirements 9, «Пасхалка „Мнемосина“»).
sealed class TapOutcome {
  const TapOutcome();
}

final class TapNothing extends TapOutcome {
  const TapNothing();
}

/// «Ещё N…», from the 4th tap.
final class TapHint extends TapOutcome {
  const TapHint(this.left);
  final int left;
}

final class TapOpen extends TapOutcome {
  const TapOpen();
}

/// Counts taps: 7 in a row, at most [maxGap] apart; a longer pause starts
/// over.
final class EasterEggCounter {
  EasterEggCounter({this.maxGap = const Duration(seconds: 1)});

  static const taps = 7;
  static const hintFrom = 4;

  final Duration maxGap;
  int _count = 0;
  DateTime? _last;

  int get count => _count;

  TapOutcome tap(DateTime now) {
    final last = _last;
    if (last == null || now.difference(last) > maxGap) _count = 0;
    _last = now;
    _count++;
    if (_count >= taps) {
      _count = 0;
      _last = null;
      return const TapOpen();
    }
    if (_count >= hintFrom) return TapHint(taps - _count);
    return const TapNothing();
  }
}

/// The poem file: first line — title, second — signature in its original
/// form, then the verse (never edited).
const poemAsset = 'assets/easter_egg/mnemosyne.txt';

/// Signature shown under the verse (requirements 9).
const poemSignature = 'Ното, 29.10.2024';

/// The window with the verse; no animation with «reduce motion».
Future<void> showMnemosynePoem(
  BuildContext context, {
  AssetBundle? bundle,
}) async {
  final text = await (bundle ?? DefaultAssetBundle.of(context)).loadString(
    poemAsset,
  );
  if (!context.mounted) return;
  final lines = text.replaceAll('\r\n', '\n').split('\n');
  final title = lines.first.trim();
  final verse = lines.skip(2).join('\n').trim();
  final reduceMotion = MediaQuery.of(context).disableAnimations;
  await showDialog<void>(
    context: context,
    animationStyle: reduceMotion ? AnimationStyle.noAnimation : null,
    builder: (context) {
      final l = MnemosL10n.of(context);
      final theme = Theme.of(context);
      return AlertDialog(
        key: const ValueKey('mnemosyne-poem'),
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(verse, style: theme.textTheme.bodyLarge),
              const SizedBox(height: 16),
              Align(
                alignment: Alignment.centerRight,
                child: Text(
                  poemSignature,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontStyle: FontStyle.italic,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.close),
          ),
        ],
      );
    },
  );
}
