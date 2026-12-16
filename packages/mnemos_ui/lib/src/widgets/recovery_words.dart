// The 24 words of the recovery key (requirements 8.4): three columns,
// numbered in rows (1 2 3 / 4 5 6 …), as they are printed.
import 'package:material_ui/material_ui.dart';

class RecoveryWordsGrid extends StatelessWidget {
  const RecoveryWordsGrid({super.key, required this.words});

  final List<String> words;

  /// Words per row, on a phone too: BIP39 words are 8 letters at most and
  /// fit three across on 360 dp (golden recovery_words_360).
  static const columns = 3;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final number = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final word = theme.textTheme.bodyLarge?.copyWith(
      fontWeight: FontWeight.w500,
    );
    Widget cell(int i) => Semantics(
      label: '${i + 1}. ${words[i]}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 22),
              child: Text(
                '${i + 1}',
                style: number,
                maxLines: 1,
                softWrap: false,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: AlignmentDirectional.centerStart,
                child: Text(words[i], style: word, maxLines: 1),
              ),
            ),
          ],
        ),
      ),
    );
    // One block for a screen reader: the words in their order.
    return Semantics(
      container: true,
      child: Table(
        children: [
          for (var r = 0; r * columns < words.length; r++)
            TableRow(
              children: [
                for (var c = 0; c < columns; c++)
                  r * columns + c < words.length
                      ? cell(r * columns + c)
                      : const SizedBox.shrink(),
              ],
            ),
        ],
      ),
    );
  }
}
