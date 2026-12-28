#!/bin/sh
# Run the Agent's container; xogta-orchestra-agent.service runs this.
#
# The signing key goes to the Agent through a named pipe, which gives it up
# once. The Agent reads it while it starts, before it takes any work, and by
# the time a job runs there is neither a key nor a database password left to
# read: a job runs as the Agent's user, so a file's mode would not keep either
# from it.
set -eu
A=/etc/xogta/agent
# shellcheck disable=SC1091 # the agent role writes it on the host
. "$A/agent.env"
umask 077
rm -rf /run/xogta-agent
mkdir -p /run/xogta-agent
cd /run/xogta-agent
cp "$A/bus-dsn" bus-dsn
mkfifo signing-key
chmod 0400 bus-dsn signing-key
chown "$AGENT_USER" bus-dsn signing-key
chown "root:${AGENT_USER#*:}" .; chmod 0750 . # what is in it changes by nobody but root
{ cat "$A/signing-key.pem" >signing-key && rm -f signing-key bus-dsn; } &

# The tools are the release that is in use now, by its own directory: a job goes on with them to its end, also when the next release comes meanwhile.
exec docker run --rm --name xogta-orchestra-agent --log-driver none \
	--network host --user "$AGENT_USER" --read-only --tmpfs /tmp \
	--cap-drop ALL --security-opt no-new-privileges \
	--env-file "$A/container.env" \
	-v /run/xogta-agent:/run/artio-orchestra:ro \
	-v "$A/tls:/etc/xogta/tls:ro" \
	-v "$A/source-secrets:/etc/xogta/source-secrets:ro" \
	-v /etc/xogta/contracts:/etc/xogta/contracts:ro \
	-v "$(readlink -f /opt/xogta/source/current):/opt/xogta/source/current:ro" \
	-v "$WORK:$WORK:ro" -v "$OUT:$OUT" \
	"$IMAGE"
