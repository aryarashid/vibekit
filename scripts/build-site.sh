#!/bin/bash
# Assembles the static GitHub Pages site from site/, docs/images/, and assets/icon.png
# without duplicating image binaries in git.
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-build/site}"
rm -rf "$out"
mkdir -p "$out/images"

cp site/index.html site/404.html site/privacy.html site/terms.html site/styles.css site/robots.txt site/sitemap.xml site/llms.txt site/favicon.svg site/site.webmanifest "$out/"
# The page shows the .webp screenshots (about 10x smaller); og:image and JSON-LD keep the .png files.
cp docs/images/*.png docs/images/*.webp "$out/images/"
cp assets/icon.png "$out/images/icon.png"

for required in \
  index.html 404.html privacy.html terms.html styles.css robots.txt sitemap.xml llms.txt favicon.svg site.webmanifest \
  images/social-preview.png images/hero-dark.png images/hero-light.png \
  images/details-dark.png images/details-light.png \
  images/prompts-dark.png images/prompts-light.png images/icon.png \
  images/hero-dark.webp images/hero-light.webp \
  images/details-dark.webp images/details-light.webp \
  images/prompts-dark.webp images/prompts-light.webp
do
  test -f "$out/$required" || { echo "Missing built site file: $out/$required" >&2; exit 1; }
done

echo "Built static site in $out"
