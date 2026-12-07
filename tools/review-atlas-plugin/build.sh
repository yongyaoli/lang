#!/usr/bin/env bash
# Build the Review Atlas Bridge jar without Gradle:
#   - compile with the IDE's bundled JBR javac against <IDE>/lib/*.jar (classpath via @argfile)
#   - package with any JDK `jar` on PATH (JBR ships no jar tool)
# Install: IDEA Settings -> Plugins -> gear -> Install Plugin from Disk -> dist/review-atlas-bridge.jar
#
# Source layout is auto-detected, so this script works both in the flat skill package
# (all files beside build.sh) and in a nested checkout (src/com/..., src/META-INF/, src/icons/).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

# Locate an IDE installation WITHOUT hardcoding any user path:
#   1. $IDEA_HOME wins; 2. common install roots per OS (JetBrains dir, Toolbox, /Applications, /opt);
#   pick the candidate whose bin/build.txt is newest (matches the most recently installed build).
ide_candidates() {
  [[ -n "${IDEA_HOME:-}" ]] && printf '%s\n' "$IDEA_HOME"
  ls -d "/c/Program Files/JetBrains/IntelliJ IDEA"* 2>/dev/null
  ls -d "${LOCALAPPDATA:-$HOME/AppData/Local}/JetBrains/Toolbox/apps/IDEA"*/*/* 2>/dev/null
  ls -d "/Applications/IntelliJ IDEA"*.app/Contents 2>/dev/null
  ls -d "$HOME/.local/share/JetBrains/Toolbox/apps/IDEA"*/*/* 2>/dev/null
  ls -d /opt/idea* /opt/intellij* 2>/dev/null
}
IDE=""
while IFS= read -r cand; do
  [[ -n "$cand" && -x "$cand/jbr/bin/javac" ]] && { IDE="$cand"; break; }
done < <(ide_candidates | while IFS= read -r p; do
           printf '%s\t%s\n' "$(stat -c %Y "$p/bin/build.txt" 2>/dev/null || echo 0)" "$p"
         done | sort -rn | cut -f2-)
if [[ -z "$IDE" ]]; then
  echo "No IntelliJ installation found. Set IDEA_HOME to your IntelliJ installation root." >&2
  exit 1
fi
if ! command -v jar >/dev/null 2>&1; then
  echo "No 'jar' tool on PATH. Install a JDK (Temurin) or add its bin to PATH." >&2
  exit 1
fi

OUT="$HERE/out"
DIST="$HERE/dist"
# 构建目录复用（沙箱环境下不调用 rm -rf；如需干净重建请手动删除 out/）。
mkdir -p "$OUT" "$DIST"
find "$OUT" -mindepth 1 -delete 2>/dev/null || true

# Windows javac cannot take a 20KB classpath on one command line and cannot read /c/... paths.
# 2026.3+ moved JCEF classes out of lib/ into plugins/jcef-plugin/lib/modules/ — include both.
CP="$( { for j in "$IDE"/lib/*.jar; do cygpath -m "$j"; done; \
        for j in "$IDE"/plugins/jcef-plugin/lib/modules/*.jar; do if [ -f "$j" ]; then cygpath -m "$j"; fi; done; } | paste -sd';' -)"

# Collect .java from either layout: flat (*.java beside build.sh) or nested (src/com/...).
mapfile -t JAVA_FILES < <(find "$HERE" -name '*.java' \
  -not -path "$OUT/*" -not -path "$DIST/*" | sort)
if [[ ${#JAVA_FILES[@]} -eq 0 ]]; then
  echo "No .java sources found under $HERE" >&2
  exit 1
fi

ARGS="$OUT/javac.args"
{
  # 插件源码只用 Java 17 语法；固定 --release 17 可同时兼容 JBR 17 / 21 的 IDE。
  printf -- '--release 17\n-encoding UTF-8\n-d "%s"\n-cp "%s"\n' "$(cygpath -m "$OUT")" "$CP"
  for f in "${JAVA_FILES[@]}"; do cygpath -m "$f"; done
} > "$ARGS"
"$IDE/jbr/bin/javac" "@$(cygpath -m "$ARGS")"
find "$OUT" -maxdepth 1 -name 'javac.args' -delete 2>/dev/null || true

# Reassemble the jar's internal resources from either layout.
# The jar itself MUST keep META-INF/ and icons/ at its root (IntelliJ plugin contract),
# independent of how the source files are laid out in the skill package.
mkdir -p "$OUT/META-INF" "$OUT/icons"
for name in plugin.xml atlas-jcef.xml; do
  while IFS= read -r f; do cp "$f" "$OUT/META-INF/"; done < <(
    find "$HERE" -name "$name" -not -path "$OUT/*" -not -path "$DIST/*"
  )
done
while IFS= read -r f; do cp "$f" "$OUT/icons/"; done < <(
  find "$HERE" -name 'reviewAtlas.svg' -not -path "$OUT/*" -not -path "$DIST/*"
)

jar cf "$DIST/review-atlas-bridge.jar" -C "$OUT" .
echo "built: $DIST/review-atlas-bridge.jar"
