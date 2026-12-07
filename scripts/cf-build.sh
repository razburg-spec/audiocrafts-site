#!/bin/sh
# Cloudflare Pages build: copy the static site into dist/, leaving out repo-only
# folders and any file over the 25 MiB per-file limit (those are served from
# GitHub by functions/files/[[path]].js).
set -e
rm -rf dist
mkdir dist
for f in * .[!.]*; do
  case "$f" in
    dist|functions|netlify|scripts|supabase|.git|.github|README.md) continue ;;
  esac
  [ -e "$f" ] && cp -R "$f" dist/
done
find dist -type f -size +25M -print -delete
# Years of experience (professional start 1999), refreshed on every deploy so
# meta descriptions stay current too: "more than N years", N = year - 2000.
EXP=$(( $(date -u +%Y) - 2000 ))
find dist -name '*.html' -exec sed -i -E \
  -e "s/(more than )[2-9][0-9]( years)/\\1${EXP}\\2/g" \
  -e "s/(<span data-exp-years>)[0-9]+(<\\/span>)/\\1${EXP}\\2/g" {} +
echo "Build done."
