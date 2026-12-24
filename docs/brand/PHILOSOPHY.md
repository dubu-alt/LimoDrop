# NaruDrop

*Naru* means a ferry landing in Korean. The penguin carries a sunset photo across the water,
just as the app moves files between an Android phone and a Mac. The green scarf trails behind
the boat to suggest motion. Keep the space above the penguin clear.

The navy tile runs from `#222B3B` to `#090B10`. The scarf uses the app's green `#1C9A52`.
The cream face and warm photo stand out at small sizes. The wordmark uses Italiana.

## Assets

- `icon.png` is the 1024 × 1024 master with transparent corners. The app and Finder share
  extension both use `Assets/AppIcon.icns`. Export 16, 32, 128, 256 and 512 point PNGs at
  1× and 2×, then package the iconset with `iconutil`.
- `site/assets/` contains the web icon, 64 px favicon and 180 px touch icon.
- Render `banner.html` in Chrome at 1600 × 520 with a transparent background for the README
  and 1200 × 630 for the social preview in `site/assets/`. Use `banner.html#en` for the
  English versions. Save the README images as `narudrop-penguin-ko.png` and `narudrop-penguin-en.png`.
  Keep the social previews named `banner.png` and `banner-en.png`.
- `legacy/` preserves the LimoDrop icon referenced by the v1.1.0 release notes.
