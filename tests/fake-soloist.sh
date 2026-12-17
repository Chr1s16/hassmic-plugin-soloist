#!/bin/sh
# A stand-in for Soloist in tests/run.sh: the daemon, setup-api-key, --version and ctl (trace, the rest recorded).
T=$SOLOIST_TEST_ROOT; F=$T/fake; ROOT=$FAKE_ROOT
case "$1" in
--version) cat "${0%/*}/.version"; exit 0;;
setup-api-key) mkdir -p "$ROOT/data/credentials"; cat > "$ROOT/data/credentials/api_key"; exit 0;;
ctl) shift
    if [ "$3" = trace ]; then touch $F/trace.feed; tail -n +1 -f $F/trace.feed & tp=$!; trap 'kill $tp; exit 0' TERM; wait $tp; exit 0; fi
    echo "ctl $*" >> $F/ctl.calls; exit 0;;
esac
echo "$*" > $F/soloist.args; env | sort > $F/soloist.env
[ -s "$ROOT/data/credentials/api_key" ] || { echo "no api key" >&2; exit 2; }
echo "soloist $(cat $ROOT/opt/soloist/.version 2>/dev/null | sed 's/^soloist //') starting"
echo "client expires in 89 days"
echo 24880 > $ROOT/data/ws.port
rm -f $F/exit_now
while :; do
    [ -f $F/exit_now ] && { rc=$(cat $F/exit_now); rm -f $F/exit_now; exit $rc; }
    sleep 1
done
