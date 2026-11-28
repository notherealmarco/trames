#!/usr/bin/env bash
# Upload the built app bundle to Google Play with Gradle Play Publisher.
#   alpha -> internal testing, beta -> closed testing ("alpha" track),
#   stable -> production. Each goes out as a completed (full) release; Google
#   reviews closed testing and production before they reach users.
# Env: CHANNEL, TAG, ANDROID_PUBLISHER_CREDENTIALS (service account JSON).
# Skipped with a warning when the credentials are missing.
set -euo pipefail
: "${CHANNEL:?}" "${TAG:?}"
if [[ -z ${ANDROID_PUBLISHER_CREDENTIALS:-} ]]; then
  echo "::warning::PLAY_SERVICE_ACCOUNT_JSON not set, skipping Google Play upload"
  exit 0
fi
case $CHANNEL in
  alpha) track=internal ;;
  beta) track=alpha ;;
  stable) track=production ;;
  *) echo "no Play track for channel $CHANNEL" >&2; exit 1 ;;
esac

# "What's new": the commit changelog, cut at a whole line to fit Play's 500
# characters (byte count, so never more than 500 characters).
dir=android/app/src/main/play/release-notes/it-IT
mkdir -p "$dir"
notes='' cut=0
while IFS= read -r line; do
  next=${notes:+$notes$'\n'}$line
  if (( $(printf '%s' "$next" | wc -c) > 490 )); then cut=1; break; fi
  notes=$next
done < <(tools/ci/release-notes.sh "$TAG")
(( cut )) && notes+=$'\n'"…"
printf '%s\n' "$notes" > "$dir/default.txt"

cd android
./gradlew --no-daemon -q publishReleaseBundle \
  --artifact-dir "$PWD/../build/app/outputs/bundle/release" \
  --track "$track" --release-status completed --release-name "${TAG#v}"
echo "uploaded ${TAG#v} to Google Play ($track)"
