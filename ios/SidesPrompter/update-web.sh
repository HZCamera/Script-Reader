#!/bin/sh
# Copies the latest web app (from the top of this repo) into the iPhone app.
# Run from this folder after changing index.html, then build again in Xcode.
set -e
cd "$(dirname "$0")"
cp ../../index.html SidesPrompter/Web/index.html
cp ../../lib/pdf.min.js ../../lib/pdf.worker.min.js SidesPrompter/Web/
echo "Web files updated."
