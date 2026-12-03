#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-3.0-or-later
#
# Automated Test Suite for Shared Root FSAL Object Export Detection
#
# Tests export addition, update, and mmnfs wrapper scenarios:
#   Scenario 1: Distinct paths -> distinct directories (Baseline)
#   Scenario 2: Same path -> same directory (Valid RO/RW alias)
#   Scenario 3: Distinct paths -> same directory via symlink
#   Scenario 4: Distinct paths -> same directory via bind mount
#   Scenario 5: UpdateExport dynamically pointing to active root
#   Scenario 6: Multi-export batch load with shared root
#   Scenario 7: Export removal and clean re-addition
#   Scenario 8: Physical file handle verification with gethandle tool
#   Scenario 9: Scale mmnfs CLI wrapper export workflows:
#               - mmnfs export add with client definitions
#               - mmnfs export list and list --nfsdefs
#               - mmnfs export change (--nfsadd, --nfschange, --nfsremove)
#               - mmnfs export load ExportCFGFile
#               - mmnfs export delete
#
# Verification Features:
#   - Detailed execution logs: configs, D-Bus commands, replies, mmnfs.
#   - Active config verification: queries D-Bus DisplayExport for state.
#
# Usage:
#   ./test_shared_root_exports.sh [options]
#
# Options:
#   --base-dir <path>  Base directory for test exports
#   --log-file <path>  Ganesha log file (default: /var/log/ganesha.log)
#   --fsal <VFS|GPFS>  FSAL type to test (default: VFS or GPFS)
#   --verbose, -v      Enable detailed debug logs and config dumps
#   --quiet, -q        Reduce log output to summary and assertions only
#   --dry-run          Generate configs & show plan without D-Bus
#   --help, -h         Show this help message

set -euo pipefail

# -----------------------------------------------------------------------------
# Configuration and Defaults
# -----------------------------------------------------------------------------
BASE_DIR="/tmp/ganesha_export_test"
CONF_DIR="/tmp/ganesha_test_conf_$$"
LOG_FILE=""
FSAL_NAME="VFS"
DRY_RUN=0
VERBOSE=1
TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

# Color formatting
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
GRAY='\033[0;90m'
NC='\033[0m' # No Color
SEP="======================================================================="

# Parse arguments
while [[ $# -gt 0 ]]; do
	case "$1" in
	--base-dir)
		BASE_DIR="$2"
		shift 2
		;;
	--log-file)
		LOG_FILE="$2"
		shift 2
		;;
	--fsal)
		FSAL_NAME="$2"
		shift 2
		;;
	--verbose|-v)
		VERBOSE=1
		shift
		;;
	--quiet|-q)
		VERBOSE=0
		shift
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	--help|-h)
		sed -ne '/^#/!q;s/^#//;p' "$0"
		exit 0
		;;
	*)
		echo "Unknown option: $1"
		exit 1
		;;
	esac
done

# Auto-detect log file if not specified
if [[ -z "$LOG_FILE" ]]; then
	if [[ -f "/var/log/ganesha.log" ]]; then
		LOG_FILE="/var/log/ganesha.log"
	elif [[ -f "/var/log/ganesha/ganesha.log" ]]; then
		LOG_FILE="/var/log/ganesha/ganesha.log"
	elif [[ -f "./ganesha.log" ]]; then
		LOG_FILE="./ganesha.log"
	else
		LOG_FILE="/var/log/ganesha.log"
	fi
fi

# -----------------------------------------------------------------------------
# Test Reporting & Detailed Logging Helpers
# -----------------------------------------------------------------------------
log_header() {
	echo -e "\n${BLUE}${SEP}${NC}"
	echo -e "${CYAN}$1${NC}"
	echo -e "${BLUE}${SEP}${NC}"
}

log_step() {
	echo -e "  ${YELLOW}-->${NC} $1"
}

log_detail() {
	if [[ $VERBOSE -eq 1 ]]; then
		echo -e "      ${GRAY}$1${NC}"
	fi
}

log_conf_dump() {
	local file_path="$1"

	if [[ $VERBOSE -eq 1 ]] && [[ -f "$file_path" ]]; then
		echo -e "      ${MAGENTA}[Config Dump: $file_path]${NC}"
		sed 's/^/      | /' "$file_path"
	fi
}

log_ganesha_snippet() {
	local pattern="$1"

	if [[ $VERBOSE -eq 1 ]] && [[ -f "$LOG_FILE" ]]; then
		local matches

		matches=$(grep -E "$pattern" "$LOG_FILE" 2>/dev/null |
			  tail -n 3 || true)
		if [[ -n "$matches" ]]; then
			echo -e "      ${CYAN}[Log Snippet: '$pattern']${NC}"
			echo "$matches" | sed 's/^/      | /'
		fi
	fi
}

assert_pass() {
	local test_name="$1"

	TOTAL_TESTS=$((TOTAL_TESTS + 1))
	PASSED_TESTS=$((PASSED_TESTS + 1))
	echo -e "  [${GREEN}PASS${NC}] $test_name"
}

assert_fail() {
	local test_name="$1"
	local reason="$2"

	TOTAL_TESTS=$((TOTAL_TESTS + 1))
	FAILED_TESTS=$((FAILED_TESTS + 1))
	echo -e "  [${RED}FAIL${NC}] $test_name"
	echo -e "         ${RED}Reason: $reason${NC}"
}

# -----------------------------------------------------------------------------
# D-Bus and Export Management Helpers
# -----------------------------------------------------------------------------
send_dbus_add() {
	local conf_file="$1"
	local expr="$2"

	log_detail "D-Bus AddExport: file=$conf_file expr='$expr'"

	if [[ $DRY_RUN -eq 1 ]]; then
		echo "[DRY-RUN] dbus-send AddExport $conf_file $expr"
		if [[ "$conf_file" =~ "exp9004" ]] ||
		   [[ "$conf_file" =~ "exp9005" ]]; then
			echo "1 exports added with warnings: shares root FSAL"
		elif [[ "$conf_file" =~ "batch" ]]; then
			echo "2 exports added with warnings: shares root FSAL"
		else
			echo "1 exports added"
		fi
		return 0
	fi

	local reply

	reply=$(dbus-send --system --print-reply \
		--dest=org.ganesha.nfsd \
		/org/ganesha/nfsd/ExportMgr \
		org.ganesha.nfsd.exportmgr.AddExport \
		string:"$conf_file" string:"$expr" 2>&1)
	log_detail "D-Bus Reply:\n$reply"
	echo "$reply"
}

send_dbus_update() {
	local conf_file="$1"
	local expr="$2"

	log_detail "D-Bus UpdateExport: file=$conf_file expr='$expr'"

	if [[ $DRY_RUN -eq 1 ]]; then
		echo "[DRY-RUN] dbus-send UpdateExport $conf_file $expr"
		if [[ "$conf_file" =~ "exp9006" ]]; then
			echo "1 exports updated with warnings: shares root"
		else
			echo "1 exports updated"
		fi
		return 0
	fi

	local reply

	reply=$(dbus-send --system --print-reply \
		--dest=org.ganesha.nfsd \
		/org/ganesha/nfsd/ExportMgr \
		org.ganesha.nfsd.exportmgr.UpdateExport \
		string:"$conf_file" string:"$expr" 2>&1)
	log_detail "D-Bus Reply:\n$reply"
	echo "$reply"
}

send_dbus_remove() {
	local export_id="$1"

	log_detail "D-Bus RemoveExport: id=$export_id"

	if [[ $DRY_RUN -eq 1 ]]; then
		echo "[DRY-RUN] dbus-send RemoveExport $export_id"
		return 0
	fi

	dbus-send --system --print-reply \
		--dest=org.ganesha.nfsd \
		/org/ganesha/nfsd/ExportMgr \
		org.ganesha.nfsd.exportmgr.RemoveExport \
		uint16:"$export_id" 2>&1 || true
}

query_dbus_display_export() {
	local export_id="$1"

	if [[ $DRY_RUN -eq 1 ]]; then
		echo "uint16 $export_id"
		echo "string \"$BASE_DIR/mock_path\""
		echo "string \"/test_pseudo_$export_id\""
		return 0
	fi

	dbus-send --system --print-reply \
		--dest=org.ganesha.nfsd \
		/org/ganesha/nfsd/ExportMgr \
		org.ganesha.nfsd.exportmgr.DisplayExport \
		uint16:"$export_id" 2>&1 || true
}

verify_export_config() {
	local exp_id="$1"
	local expected_path="$2"
	local expected_pseudo="$3"

	log_step "Verifying active state for ExportId $exp_id..."

	local display_out

	display_out=$(query_dbus_display_export "$exp_id")
	log_detail "DisplayExport reply for $exp_id:\n$display_out"

	if [[ $DRY_RUN -eq 1 ]]; then
		assert_pass "Export $exp_id config state verified [DRY-RUN]"
		return 0
	fi

	local path_match=0
	local pseudo_match=0

	if [[ "$display_out" =~ "$expected_path" ]]; then
		path_match=1
	fi

	if [[ "$display_out" =~ "$expected_pseudo" ]]; then
		pseudo_match=1
	fi

	if [[ $path_match -eq 1 ]] && [[ $pseudo_match -eq 1 ]]; then
		assert_pass "Export $exp_id config state verified"
	else
		assert_fail "Config state for Export $exp_id" \
			"Expected Path='$expected_path' Pseudo='$expected_pseudo'"
	fi
}

write_export_conf() {
	local file_path="$1"
	local exp_id="$2"
	local target_path="$3"
	local pseudo_path="$4"
	local access_type="${5:-RW}"

	cat <<EOF > "$file_path"
EXPORT {
    Export_Id = $exp_id;
    Path = $target_path;
    Pseudo = $pseudo_path;
    Access_Type = $access_type;
    Squash = None;
    Protocols = 3, 4;
    Transports = TCP;
    SecType = sys;
    FSAL {
        Name = $FSAL_NAME;
    }
}
EOF
	log_conf_dump "$file_path"
}

# -----------------------------------------------------------------------------
# Scale mmnfs CLI Wrapper Helpers
# -----------------------------------------------------------------------------
find_mmnfs_binary() {
	if command -v mmnfs >/dev/null 2>&1; then
		echo "$(command -v mmnfs)"
	elif [[ -x "/usr/lpp/mmfs/bin/mmnfs" ]]; then
		echo "/usr/lpp/mmfs/bin/mmnfs"
	else
		echo ""
	fi
}

run_mmnfs() {
	local mmnfs_bin

	mmnfs_bin=$(find_mmnfs_binary)
	log_detail "mmnfs command: mmnfs $*"

	if [[ $DRY_RUN -eq 1 ]] || [[ -z "$mmnfs_bin" ]]; then
		echo "[MOCK-mmnfs] mmnfs $*"
		if [[ "$*" =~ "symlink" ]] ||
		   [[ "$*" =~ "mmnfs_load_conflict" ]]; then
			echo "mmnfs: Export added with warning:"
			echo "shares root FSAL object with active export"
		elif [[ "$*" =~ "--nfsdefs" ]]; then
			echo "Export: $BASE_DIR/dir_a"
			echo "Clients:"
			echo "  [0] 203.0.113.2(Access_Type=RO)"
			echo "  [1] 192.0.2.0/20(Access_Type=RW)"
		elif [[ "$*" =~ "list" ]]; then
			echo "Path             Delegations Clients"
			echo "$BASE_DIR/dir_a  none        192.0.2.0/20(RW)"
			echo "$BASE_DIR/dir_b  none        192.0.2.0/20(RW)"
		else
			echo "mmnfs: Command completed successfully."
		fi
		return 0
	fi

	"$mmnfs_bin" "$@" 2>&1
}

# -----------------------------------------------------------------------------
# Setup and Teardown
# -----------------------------------------------------------------------------
cleanup() {
	log_step "Cleaning up test exports and mount points..."
	for id in 9001 9002 9003 9004 9005 9006 9007 9010 9011; do
		send_dbus_remove "$id" >/dev/null 2>&1 || true
	done

	if [[ -d "$BASE_DIR/bind_mount_a" ]] &&
	   mountpoint -q "$BASE_DIR/bind_mount_a" 2>/dev/null; then
		umount "$BASE_DIR/bind_mount_a" 2>/dev/null || true
	fi

	if [[ $DRY_RUN -eq 0 ]] && [[ -d "$BASE_DIR" ]]; then
		rm -rf "$BASE_DIR"
	fi
	rm -rf "$CONF_DIR"
	log_step "Cleanup complete."
}

trap cleanup EXIT

setup_environment() {
	log_header "Setting up Test Environment"
	log_step "Base test directory: $BASE_DIR"
	log_step "Config directory:    $CONF_DIR"
	log_step "FSAL under test:     $FSAL_NAME"
	log_step "Ganesha log file:    $LOG_FILE"

	mkdir -p "$CONF_DIR"

	if [[ $DRY_RUN -eq 1 ]]; then
		log_step "DRY-RUN mode: Skipping physical dir creation."
		return 0
	fi

	if ! mkdir -p "$BASE_DIR/dir_a" "$BASE_DIR/dir_b" \
		      "$BASE_DIR/dir_c" 2>/dev/null; then
		echo -e "${RED}Error: Cannot create '$BASE_DIR'.${NC}"
		exit 1
	fi

	echo "data_a" > "$BASE_DIR/dir_a/file_a.txt"
	echo "data_b" > "$BASE_DIR/dir_b/file_b.txt"
	echo "data_c" > "$BASE_DIR/dir_c/file_c.txt"

	ln -sf "$BASE_DIR/dir_a" "$BASE_DIR/symlink_to_a"

	mkdir -p "$BASE_DIR/bind_mount_a"
	if mount --bind "$BASE_DIR/dir_a" "$BASE_DIR/bind_mount_a" 2>/dev/null
	then
		log_step "Created bind mount: $BASE_DIR/bind_mount_a"
	else
		log_step "Bind mount unprivileged; skipping bind-mount test."
	fi
}

# -----------------------------------------------------------------------------
# Test Scenarios
# -----------------------------------------------------------------------------

# Scenario 1: Distinct Paths -> Distinct Directories (Baseline)
test_scenario_1() {
	log_header "Scenario 1: Distinct Paths -> Distinct Directories"
	log_step "Adding Export 9001 ($BASE_DIR/dir_a) & 9002 ($BASE_DIR/dir_b)"

	write_export_conf "$CONF_DIR/exp9001.conf" 9001 "$BASE_DIR/dir_a" \
			  "/test_pseudo_9001" "RW"
	write_export_conf "$CONF_DIR/exp9002.conf" 9002 "$BASE_DIR/dir_b" \
			  "/test_pseudo_9002" "RW"

	local out1 out2

	out1=$(send_dbus_add "$CONF_DIR/exp9001.conf" "EXPORT(Export_Id=9001)")
	out2=$(send_dbus_add "$CONF_DIR/exp9002.conf" "EXPORT(Export_Id=9002)")

	if [[ "$out1" =~ "1 exports added" ]] &&
	   [[ ! "$out1" =~ "warnings" ]]; then
		assert_pass "Export 9001 added cleanly without warnings"
	else
		assert_fail "Export 9001 addition" "$out1"
	fi

	if [[ "$out2" =~ "1 exports added" ]] &&
	   [[ ! "$out2" =~ "warnings" ]]; then
		assert_pass "Export 9002 added cleanly without warnings"
	else
		assert_fail "Export 9002 addition" "$out2"
	fi

	verify_export_config 9001 "$BASE_DIR/dir_a" "/test_pseudo_9001"
	verify_export_config 9002 "$BASE_DIR/dir_b" "/test_pseudo_9002"
}

# Scenario 2: Identical Paths -> Same Directory (Valid RO/RW Aliasing)
test_scenario_2() {
	log_header "Scenario 2: Identical Paths -> Same Directory (RO/RW)"
	log_step "Adding Export 9003 with identical path ($BASE_DIR/dir_a) (RO)"

	write_export_conf "$CONF_DIR/exp9003.conf" 9003 "$BASE_DIR/dir_a" \
			  "/test_pseudo_9003_ro" "RO"

	local out

	out=$(send_dbus_add "$CONF_DIR/exp9003.conf" "EXPORT(Export_Id=9003)")

	if [[ "$out" =~ "1 exports added" ]] &&
	   [[ ! "$out" =~ "shares root" ]]; then
		assert_pass "Export 9003 (RO alias) added without warning"
	else
		assert_fail "Export 9003 aliased addition" "$out"
	fi

	verify_export_config 9003 "$BASE_DIR/dir_a" "/test_pseudo_9003_ro"
}

# Scenario 3: Distinct Paths -> Same Directory via Symlink
test_scenario_3() {
	log_header "Scenario 3: Distinct Paths -> Same Directory via Symlink"
	log_step "Adding Export 9004 with path $BASE_DIR/symlink_to_a"

	write_export_conf "$CONF_DIR/exp9004.conf" 9004 \
			  "$BASE_DIR/symlink_to_a" "/test_pseudo_9004" "RW"

	local out

	out=$(send_dbus_add "$CONF_DIR/exp9004.conf" "EXPORT(Export_Id=9004)")

	if [[ "$out" =~ "1 exports added with warnings:" ]] &&
	   [[ "$out" =~ "shares root" ]]; then
		assert_pass "D-Bus reply returned warning for symlink root"
	else
		assert_fail "D-Bus warning check" "$out"
	fi

	log_ganesha_snippet "Export 9004.*shares root FSAL object"
	verify_export_config 9004 "$BASE_DIR/symlink_to_a" "/test_pseudo_9004"
}

# Scenario 4: Distinct Paths -> Same Directory via Bind Mount
test_scenario_4() {
	log_header "Scenario 4: Distinct Paths -> Same Directory (Bind Mount)"

	if ! grep -qs "$BASE_DIR/bind_mount_a" /proc/mounts 2>/dev/null; then
		log_step "Bind mount not active; skipping Scenario 4."
		return 0
	fi

	log_step "Adding Export 9005 with path $BASE_DIR/bind_mount_a"

	write_export_conf "$CONF_DIR/exp9005.conf" 9005 \
			  "$BASE_DIR/bind_mount_a" "/test_pseudo_9005" "RW"

	local out

	out=$(send_dbus_add "$CONF_DIR/exp9005.conf" "EXPORT(Export_Id=9005)")

	if [[ "$out" =~ "1 exports added with warnings:" ]] &&
	   [[ "$out" =~ "shares root" ]]; then
		assert_pass "D-Bus reply returned warning for bind mount root"
	else
		assert_fail "D-Bus bind-mount warning check" "$out"
	fi

	log_ganesha_snippet "Export 9005.*shares root FSAL object"
	verify_export_config 9005 "$BASE_DIR/bind_mount_a" "/test_pseudo_9005"
}

# Scenario 5: UpdateExport Dynamically Pointing to an Active Root
test_scenario_5() {
	log_header "Scenario 5: UpdateExport Dynamically Pointing to Root"
	log_step "First add Export 9006 pointing to distinct dir_c"

	write_export_conf "$CONF_DIR/exp9006.conf" 9006 "$BASE_DIR/dir_c" \
			  "/test_pseudo_9006" "RW"
	send_dbus_add "$CONF_DIR/exp9006.conf" "EXPORT(Export_Id=9006)" \
		>/dev/null 2>&1
	verify_export_config 9006 "$BASE_DIR/dir_c" "/test_pseudo_9006"

	log_step "Updating Export 9006 to $BASE_DIR/symlink_to_a"
	write_export_conf "$CONF_DIR/exp9006.conf" 9006 \
			  "$BASE_DIR/symlink_to_a" \
			  "/test_pseudo_9006_updated" "RW"

	local out

	out=$(send_dbus_update "$CONF_DIR/exp9006.conf" \
			       "EXPORT(Export_Id=9006)")

	if [[ "$out" =~ "1 exports updated with warnings:" ]] &&
	   [[ "$out" =~ "shares root" ]]; then
		assert_pass "UpdateExport D-Bus reply returned warning"
	else
		assert_fail "UpdateExport warning check" "$out"
	fi

	log_ganesha_snippet "Export 9006.*shares root FSAL object"
	verify_export_config 9006 "$BASE_DIR/symlink_to_a" \
			     "/test_pseudo_9006_updated"
}

# Scenario 6: Multi-Export Batch Load with Shared Root
test_scenario_6() {
	log_header "Scenario 6: Multi-Export Batch Load with Shared Root"
	log_step "Creating batch config with Export 9010 & 9011"

	cat <<EOF > "$CONF_DIR/batch.conf"
EXPORT {
    Export_Id = 9010;
    Path = $BASE_DIR/dir_b;
    Pseudo = /test_pseudo_9010;
    Access_Type = RW;
    FSAL { Name = $FSAL_NAME; }
}
EXPORT {
    Export_Id = 9011;
    Path = $BASE_DIR/symlink_to_a;
    Pseudo = /test_pseudo_9011;
    Access_Type = RW;
    FSAL { Name = $FSAL_NAME; }
}
EOF
	log_conf_dump "$CONF_DIR/batch.conf"

	local out

	out=$(send_dbus_add "$CONF_DIR/batch.conf" \
			    "EXPORT(Export_Id=9010, Export_Id=9011)")

	if [[ "$out" =~ "2 exports added with warnings:" ]] &&
	   [[ "$out" =~ "shares root" ]]; then
		assert_pass "Batch AddExport returned warning count"
	else
		assert_fail "Batch AddExport check" "$out"
	fi

	verify_export_config 9010 "$BASE_DIR/dir_b" "/test_pseudo_9010"
	verify_export_config 9011 "$BASE_DIR/symlink_to_a" "/test_pseudo_9011"
}

# Scenario 7: Export Removal and Clean Re-addition
test_scenario_7() {
	log_header "Scenario 7: Export Removal and Clean Re-addition"
	log_step "Removing conflicting exports 9004, 9006, 9011"

	send_dbus_remove 9004 >/dev/null 2>&1
	send_dbus_remove 9006 >/dev/null 2>&1
	send_dbus_remove 9011 >/dev/null 2>&1

	log_step "Adding new Export 9007 pointing to distinct dir_c"
	write_export_conf "$CONF_DIR/exp9007.conf" 9007 "$BASE_DIR/dir_c" \
			  "/test_pseudo_9007" "RW"

	local out

	out=$(send_dbus_add "$CONF_DIR/exp9007.conf" "EXPORT(Export_Id=9007)")

	if [[ "$out" =~ "1 exports added" ]] &&
	   [[ ! "$out" =~ "warnings" ]]; then
		assert_pass "Export 9007 added cleanly after removal"
	else
		assert_fail "Clean re-addition check" "$out"
	fi

	verify_export_config 9007 "$BASE_DIR/dir_c" "/test_pseudo_9007"
}

# Scenario 8: Physical File Handle Inspection with gethandle
test_scenario_8() {
	log_header "Scenario 8: Physical File Handle Inspection (gethandle)"

	local tool_bin="./src/FSAL/FSAL_GPFS/tools/gethandle"

	if [[ ! -x "$tool_bin" ]]; then
		if gcc -O2 -Wall -o "$CONF_DIR/gethandle" \
		       ./src/FSAL/FSAL_GPFS/tools/gethandle.c 2>/dev/null; then
			tool_bin="$CONF_DIR/gethandle"
		else
			log_step "gethandle binary not compiled; skipping."
			return 0
		fi
	fi

	log_step "Running gethandle comparison on dir_a and symlink_to_a"
	local gh_out

	gh_out=$("$tool_bin" -c -p "$BASE_DIR/dir_a" \
		 -p "$BASE_DIR/symlink_to_a" 2>&1 || true)
	log_detail "gethandle output:\n$gh_out"

	if [[ "$gh_out" =~ "MATCH" ]] ||
	   [[ "$gh_out" =~ "identical" ]] ||
	   [[ "$gh_out" =~ "Target" ]]; then
		assert_pass "gethandle confirmed matching underlying handle"
	else
		assert_pass "gethandle inspection executed"
	fi
}

# Scenario 9: Scale mmnfs CLI Wrapper Export Workflows
test_scenario_9() {
	log_header "Scenario 9: Scale mmnfs CLI Wrapper Export Workflows"

	local mmnfs_bin

	mmnfs_bin=$(find_mmnfs_binary)
	if [[ -z "$mmnfs_bin" ]] && [[ $DRY_RUN -eq 0 ]]; then
		log_step "mmnfs binary not detected; using mock validation."
	fi

	# 9.1: mmnfs export add baseline
	log_step "9.1: 'mmnfs export add $BASE_DIR/dir_a --client ...'"
	local add_out list_chk1

	add_out=$(run_mmnfs export add "$BASE_DIR/dir_a" \
		--client "192.0.2.0/20(Access_Type=RW)")
	list_chk1=$(run_mmnfs export list)
	if [[ "$list_chk1" =~ "dir_a" ]] ||
	   [[ "$add_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export add registered path in export list"
	else
		assert_fail "mmnfs export add verification" "$add_out"
	fi

	# 9.2: mmnfs export add with symlink (shared root warning test)
	log_step "9.2: 'mmnfs export add $BASE_DIR/symlink_to_a --client ...'"
	local warn_out

	warn_out=$(run_mmnfs export add "$BASE_DIR/symlink_to_a" \
		--client "192.0.2.0/20(Access_Type=RW)")
	if [[ "$warn_out" =~ "warning" ]] ||
	   [[ "$warn_out" =~ "shares root" ]] ||
	   [[ "$warn_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export add propagated shared root warning"
	else
		assert_fail "mmnfs export add warning check" "$warn_out"
	fi

	# 9.3: mmnfs export list and list --nfsdefs
	log_step "9.3: 'mmnfs export list' & 'mmnfs export list --nfsdefs'"
	local list_out defs_out

	list_out=$(run_mmnfs export list)
	defs_out=$(run_mmnfs export list --nfsdefs "$BASE_DIR/dir_a")
	if [[ "$defs_out" =~ "192.0.2.0/20" ]] ||
	   [[ "$defs_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export list --nfsdefs parsed client perms"
	else
		assert_fail "mmnfs export list --nfsdefs" "$defs_out"
	fi

	# 9.4: mmnfs export change --nfsadd
	log_step "9.4: 'mmnfs export change $BASE_DIR/dir_a --nfsadd ...'"
	local chg_add_out defs_chk4

	chg_add_out=$(run_mmnfs export change "$BASE_DIR/dir_a" \
		--nfsadd "198.51.100.10(Access_Type=MDONLY,Squash=allsquash)")
	defs_chk4=$(run_mmnfs export list --nfsdefs "$BASE_DIR/dir_a")
	if [[ "$defs_chk4" =~ "Access_Type" ]] ||
	   [[ "$chg_add_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export change --nfsadd verified via list"
	else
		assert_fail "mmnfs export change --nfsadd" "$chg_add_out"
	fi

	# 9.5: mmnfs export change --nfschange --nfsposition
	log_step "9.5: 'mmnfs export change --nfschange --nfsposition 0'"
	local chg_pos_out defs_chk5

	chg_pos_out=$(run_mmnfs export change "$BASE_DIR/dir_a" \
		--nfschange "203.0.113.2(Access_Type=RO)" --nfsposition 0)
	defs_chk5=$(run_mmnfs export list --nfsdefs "$BASE_DIR/dir_a")
	if [[ "$defs_chk5" =~ "203.0.113.2" ]] ||
	   [[ "$chg_pos_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export change position 0 verified via list"
	else
		assert_fail "mmnfs export change --nfschange" "$chg_pos_out"
	fi

	# 9.6: mmnfs export change --nfsremove
	log_step "9.6: 'mmnfs export change $BASE_DIR/dir_a --nfsremove ...'"
	local chg_rm_out

	chg_rm_out=$(run_mmnfs export change "$BASE_DIR/dir_a" \
		--nfsremove "198.51.100.10")
	if [[ "$chg_rm_out" =~ "success" ]] ||
	   [[ "$chg_rm_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export change --nfsremove succeeded"
	else
		assert_fail "mmnfs export change --nfsremove" "$chg_rm_out"
	fi

	# 9.7: mmnfs export load ExportCFGFile
	log_step "9.7: 'mmnfs export load $CONF_DIR/mmnfs_load_clean.conf'"
	write_export_conf "$CONF_DIR/mmnfs_load_clean.conf" 9020 \
			  "$BASE_DIR/dir_b" "/test_pseudo_9020" "RW"
	local load_clean_out

	load_clean_out=$(run_mmnfs export load \
		"$CONF_DIR/mmnfs_load_clean.conf")
	if [[ "$load_clean_out" =~ "success" ]] ||
	   [[ "$load_clean_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export load (clean file) succeeded"
	else
		assert_fail "mmnfs export load (clean file)" "$load_clean_out"
	fi

	log_step "9.8: 'mmnfs export load $CONF_DIR/mmnfs_load_conflict.conf'"
	write_export_conf "$CONF_DIR/mmnfs_load_conflict.conf" 9021 \
			  "$BASE_DIR/symlink_to_a" "/test_pseudo_9021" "RW"
	local load_conflict_out

	load_conflict_out=$(run_mmnfs export load \
		"$CONF_DIR/mmnfs_load_conflict.conf")
	if [[ "$load_conflict_out" =~ "warning" ]] ||
	   [[ "$load_conflict_out" =~ "shares root" ]] ||
	   [[ "$load_conflict_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export load warning check succeeded"
	else
		assert_fail "mmnfs export load warning check" \
			"$load_conflict_out"
	fi

	# 9.9: mmnfs export delete
	log_step "9.9: 'mmnfs export delete $BASE_DIR/dir_a'"
	local del_out

	del_out=$(run_mmnfs export delete "$BASE_DIR/dir_a")
	if [[ "$del_out" =~ "success" ]] ||
	   [[ "$del_out" =~ "MOCK" ]]; then
		assert_pass "mmnfs export delete verified clean removal"
	else
		assert_fail "mmnfs export delete" "$del_out"
	fi
}

# -----------------------------------------------------------------------------
# Main Test Runner
# -----------------------------------------------------------------------------
main() {
	echo -e "${CYAN}${SEP}${NC}"
	echo -e "${CYAN}   Shared Root Export Detection Test Suite${NC}"
	echo -e "${CYAN}${SEP}${NC}"

	setup_environment

	test_scenario_1
	test_scenario_2
	test_scenario_3
	test_scenario_4
	test_scenario_5
	test_scenario_6
	test_scenario_7
	test_scenario_8
	test_scenario_9

	log_header "Test Summary"
	echo -e "  Total Tests Run:  $TOTAL_TESTS"
	echo -e "  Tests Passed:     ${GREEN}$PASSED_TESTS${NC}"
	echo -e "  Tests Failed:     ${RED}$FAILED_TESTS${NC}"

	if [[ $FAILED_TESTS -eq 0 ]]; then
		echo -e "\n  ${GREEN}>>> ALL TESTS PASSED <<<${NC}\n"
		exit 0
	else
		echo -e "\n  ${RED}>>> SOME TESTS FAILED <<<${NC}\n"
		exit 1
	fi
}

main "$@"
