#!/usr/bin/env bash
# Create or reset a read-only MongoDB user for mongo-readonly-mcp.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: create-reader-user.sh [options] --db NAME --password-file FILE CONNECTION READER_USER

Creates a MongoDB user with only the built-in read role, checks that it can log in
with exactly those roles, and writes its random password to FILE (mode 600).
Nothing secret is printed. MongoDB hashes the password on the server, so connect
over TLS or a trusted tunnel.

CONNECTION   mongodb:// URI with the admin username and no password, for example
             'mongodb://admin@127.0.0.1:27017/?authSource=admin&directConnection=true'.
             Give the admin password in MONGO_ADMIN_PASSWORD.
READER_USER  name of the user to create.

Options:
  --db NAME             database to grant read on; repeat for more (required)
  --auth-db NAME        database to create the user in (default: the first --db)
  --password-file FILE  new file for the generated password (required)
  --reuse-password      read the password from an existing FILE instead, for example
                        to give the user the same password in another environment
  --reset               if READER_USER exists, set the password and replace its roles
  -h, --help            show this help

Example:
  MONGO_ADMIN_PASSWORD=... scripts/create-reader-user.sh --db inventory \
    --password-file ~/.mongo-readonly/inventory.pw \
    'mongodb://admin@127.0.0.1:27017/?authSource=admin&directConnection=true' readonly_user

Then set the profile's username to READER_USER, its password from FILE, and its
authSource to the --auth-db. Requires mongosh and openssl. Run it yourself, not
through the MCP server.
EOF
}

die() { printf '%s\n' "$*" >&2; exit 1; }

dbs=() auth_db='' pwfile='' reuse=0 reset=0
while (($#)); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --db) dbs+=("${2:?--db needs a value}"); shift 2 ;;
    --auth-db) auth_db=${2:?--auth-db needs a value}; shift 2 ;;
    --password-file) pwfile=${2:?--password-file needs a value}; shift 2 ;;
    --reuse-password) reuse=1; shift ;;
    --reset) reset=1; shift ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done
(($# == 2)) && [[ -n $1 && -n $2 && -n $pwfile ]] && ((${#dbs[@]})) || { usage >&2; exit 2; }
conn=$1 reader=$2
auth_db=${auth_db:-${dbs[0]}}
[[ $conn =~ ^mongodb(\+srv)?:// ]] || die "CONNECTION must be a mongodb:// or mongodb+srv:// URI."
[[ ! $conn =~ ^mongodb(\+srv)?://[^/@]*:[^/@]*@ ]] || die "Remove the password from CONNECTION; use MONGO_ADMIN_PASSWORD."
[[ -n ${MONGO_ADMIN_PASSWORD:-} ]] || die "Set MONGO_ADMIN_PASSWORD to the admin password."
mongosh=${MONGOSH:-mongosh}
command -v "$mongosh" >/dev/null || die "mongosh not found. Install it or set MONGOSH."

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
generated=0
if ((reuse)); then
  [[ -s $pwfile ]] || die "$pwfile is missing or empty."
  READER_PW=$(head -n 1 "$pwfile")
else
  [[ ! -e $pwfile ]] || die "$pwfile already exists; choose a new file or use --reuse-password."
  command -v openssl >/dev/null || die "openssl is required."
  # 32 random bytes as base64url: 43 characters, 256 bits.
  READER_PW=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')
  (umask 077; set -o noclobber; printf '%s\n' "$READER_PW" > "$pwfile")
  generated=1
fi

export READER_PW READER_USER=$reader AUTH_DB=$auth_db RESET=$reset CONN=$conn MONGO_ADMIN_PASSWORD
READER_DBS=$(printf '%s\n' "${dbs[@]}"); export READER_DBS

cat > "$tmp/run.js" <<'JS'
const env = process.env;
const secrets = [env.READER_PW, env.MONGO_ADMIN_PASSWORD];
const say = (m) => print(secrets.reduce((s, x) => s.split(x).join('***'), String(m)));
const uri = (user, pw, authDb) => {
  const u = new URL(env.CONN);
  if (user) u.username = encodeURIComponent(user);
  u.password = encodeURIComponent(pw);
  if (authDb) u.searchParams.set('authSource', authDb);
  return u.toString();
};
let changed = false;
try {
  const dbs = env.READER_DBS.trim().split('\n');
  const roles = dbs.map((db) => ({ role: 'read', db }));
  const authDb = new Mongo(uri(null, env.MONGO_ADMIN_PASSWORD)).getDB(env.AUTH_DB);
  if (authDb.getUser(env.READER_USER)) {
    if (env.RESET !== '1') {
      say(`User ${env.READER_USER} already exists in ${env.AUTH_DB}. Use --reset to set its password and roles.`);
      quit(1);
    }
    authDb.updateUser(env.READER_USER, { pwd: env.READER_PW, roles });
  } else {
    authDb.createUser({ user: env.READER_USER, pwd: env.READER_PW, roles });
  }
  changed = true;
  const status = new Mongo(uri(env.READER_USER, env.READER_PW, env.AUTH_DB))
    .getDB(env.AUTH_DB).runCommand({ connectionStatus: 1 });
  const got = status.authInfo.authenticatedUserRoles;
  const ok = got.length === roles.length && got.every((r) => r.role === 'read' && dbs.includes(r.db));
  if (!ok) { say(`Login check failed: unexpected roles ${JSON.stringify(got)}.`); quit(2); }
} catch (e) {
  say(`Error: ${e.message}`);
  quit(changed ? 2 : 1);
}
JS

set +e
"$mongosh" --nodb --norc --quiet "$tmp/run.js" >&2
rc=$?
set -e
case $rc in
  0) printf 'User %s (authSource %s) is ready with read-only roles. Password in %s.\n' "$reader" "$auth_db" "$pwfile" ;;
  1) ((generated)) && rm -f "$pwfile"; die "No changes made." ;;
  *) die "User $reader was set up, but its login check failed. Password kept in $pwfile." ;;
esac
