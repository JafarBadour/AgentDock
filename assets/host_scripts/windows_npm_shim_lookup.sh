for n in {{names}}; do
  f="$APPDATA/npm/$n.cmd"
  if [ -f "$f" ]; then cygpath -w "$f"; exit 0; fi
done
for n in {{names}}; do
  w="$(where.exe "$n" 2>/dev/null | tr -d '\r' | grep -iE '\.(cmd|exe|bat)$' | head -n 1)"
  if [ -n "$w" ]; then printf '%s\n' "$w"; exit 0; fi
done
exit 0
