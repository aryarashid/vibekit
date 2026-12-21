#!/bin/bash
# Assembles the static GitHub Pages site from site/, docs/images/, and assets/icon.png
# without duplicating image binaries in git.
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-build/site}"
rm -rf "$out"
mkdir -p "$out/images"

cp site/workspace-tour.mp4 site/index.html site/404.html site/privacy.html site/terms.html site/styles.css site/robots.txt site/sitemap.xml site/llms.txt site/favicon.svg site/site.webmanifest "$out/"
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

# Each sitemap <lastmod> is the UTC date of the last commit that changed that page, so a release that edits a
# page (its version strings, for example) cannot leave a stale date behind. That needs the full git history.
if git rev-parse --git-dir > /dev/null 2>&1; then
  if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
    echo "build-site.sh needs full git history to date sitemap.xml (actions/checkout: fetch-depth: 0)" >&2
    exit 1
  fi
  python3 - "$out/sitemap.xml" <<'EOF'
import datetime, os, re, subprocess, sys

path = sys.argv[1]
origin = "https://aryarashid.github.io/vibekit/"
sitemap = open(path, encoding="utf-8").read()

def stamp(match):
    block = match.group(0)
    loc = re.search(r"<loc>\s*([^<]+?)\s*</loc>", block).group(1)
    if not loc.startswith(origin):
        sys.exit(f"sitemap.xml lists a URL outside {origin}: {loc}")
    source = os.path.join("site", loc[len(origin):] or "index.html")
    if not os.path.isfile(source):
        sys.exit(f"sitemap.xml lists {loc}, but {source} does not exist")
    date = subprocess.run(["git", "log", "-1", "--date=format-local:%Y-%m-%d", "--format=%cd", "--", source],
                          capture_output=True, text=True, check=True, env={**os.environ, "TZ": "UTC"}).stdout.strip()
    # A page with no commit yet is being added right now.
    date = date or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    if "<lastmod>" not in block:
        sys.exit(f"sitemap.xml entry for {loc} has no <lastmod>")
    return re.sub(r"<lastmod>[^<]*</lastmod>", f"<lastmod>{date}</lastmod>", block)

open(path, "w", encoding="utf-8").write(re.sub(r"<url>.*?</url>", stamp, sitemap, flags=re.S))
EOF
else
  echo "warning: not a git checkout, so sitemap.xml keeps its committed <lastmod> dates" >&2
fi

echo "Built static site in $out"
