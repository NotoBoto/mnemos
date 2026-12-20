import 'package:flutter/foundation.dart'
    show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/services.dart' show rootBundle;
import 'package:material_ui/material_ui.dart';

/// The identity in the app (design decisions 16.12.2026; the sources are
/// in `assets/brand/svg`, the PNG made once by `tools/brand_assets.py`: no
/// SVG package in the app). Each image has a light-theme variant with the
/// rim (#8A6A1E) or the dark text (#7C5600). Decorative: hidden from the
/// screen reader, the text next to them says the same.
enum BrandArt {
  /// The coin and «MNEMOS» under it: the welcome and the PC wizard panel.
  splash('splash', 300, 300),

  /// The coin and «MNEMOS» beside it: the PC wizard panel on later steps.
  lockup('lockup', 200, 49.26),

  /// The coin alone.
  coin('coin', 120, 120),

  /// The meander strip at the bottom of the PC wizard panel.
  meander('meander', 360, 17.7);

  const BrandArt(this.file, this.width, this.height);
  final String file;
  final double width;
  final double height;

  String asset(Brightness b) =>
      'assets/brand/img/$file${b == Brightness.light ? '_light' : ''}.png';
}

class BrandImage extends StatelessWidget {
  const BrandImage(this.art, {super.key, this.width});
  final BrandArt art;

  /// The art's own width when null; the height follows.
  final double? width;

  @override
  Widget build(BuildContext context) {
    final w = width ?? art.width;
    return Image.asset(
      art.asset(Theme.of(context).brightness),
      width: w,
      height: w * art.height / art.width,
      excludeFromSemantics: true,
      filterQuality: FilterQuality.medium,
    );
  }
}

/// The licence of Cormorant SC, the font «MNEMOS» is drawn from (OFL 1.1),
/// on the licences page. Once per process.
void registerBrandLicenses() {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    final text = await rootBundle.loadString(brandFontLicense);
    yield LicenseEntryWithLineBreaks(const [brandFontPackage], text);
  });
}

const brandFontLicense = 'assets/brand/licenses/CormorantSC-OFL.txt';

/// The name the font's licence is registered under.
const brandFontPackage = 'Cormorant SC (Mnemos logo)';
var _registered = false;
