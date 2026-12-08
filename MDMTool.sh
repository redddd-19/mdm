#!/bin/bash
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
BRIGHT_YELLOW='\033[93m'
NC='\033[0m'

echo ""
echo -e "Auto Tools for macOS (Recovery only)"
echo ""

PS3='Please enter your choice: '
options=(
    "Bypass on Recovery"
    "Disable Notification (Recovery)"
    "Check Target Volume Status"
    "Quit"
)

DOMAINS=(
    "iprofiles.apple.com"
    "mdmenrollment.apple.com"
    "deviceenrollment.apple.com"
    "albert.apple.com"
    "gdmf.apple.com"
    "axm-adm-enroll.apple.com"
    "axm-adm-mdm.apple.com"
    "axm-adm-scep.apple.com"
    "configuration.apple.com"
)

# ---------------------------------------------------------------
# Dynamically detect the mounted target volumes (Smarter detection)
# ---------------------------------------------------------------
DATA_VOL=""
SYS_VOL=""
detect_volumes() {
    DATA_VOL=""
    SYS_VOL=""

    # Priority 1: Look for standard macOS naming (" - Data")
    for vol in /Volumes/*; do
        if [[ "$vol" == *" - Data" ]] && [ -d "$vol/private/var/db/dslocal" ]; then
            DATA_VOL="$vol"
            SYS_VOL="${vol% - Data}"
            return
        fi
    done

    # Priority 2: Look for a volume named exactly "Data"
    if [ -d "/Volumes/Data/private/var/db/dslocal" ]; then
        DATA_VOL="/Volumes/Data"
        return
    fi

    # Priority 3: Fallback (Any volume containing the system files)
    for vol in /Volumes/*; do
        if [ -d "$vol/private/var/db/dslocal" ]; then
            DATA_VOL="$vol"
            break
        fi
    done

    for vol in /Volumes/*; do
        if [ -d "$vol/System/Library/CoreServices" ]; then
            SYS_VOL="$vol"
            break
        fi
    done
}
detect_volumes

# ---------------------------------------------------------------
# Locate the writable hosts file on the mounted target.
# ---------------------------------------------------------------
find_hosts_target() {
    local candidates=()
    [ -n "$SYS_VOL" ] && candidates+=("$SYS_VOL/etc/hosts")
    [ -n "$DATA_VOL" ] && candidates+=("$DATA_VOL/private/etc/hosts")
    [ -n "$SYS_VOL" ] && candidates+=("$SYS_VOL/private/etc/hosts")
    
    local c
    for c in "${candidates[@]}"; do
        if [ -f "$c" ]; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------
# Clear activation records on a mounted (Recovery) volume
# ---------------------------------------------------------------
clear_recovery_flags() {
    local settings_dir="$1"
    if [ -d "$settings_dir" ]; then
        rm -f "$settings_dir/.cloudConfigHasActivationRecord" \
              "$settings_dir/.cloudConfigRecordFound" \
              "$settings_dir/.cloudConfigTimerCheck" \
              "$settings_dir/com.apple.mdm.depnag.plist" \
              "$settings_dir/com.apple.mdm.prelogin.plist" \
              "$settings_dir/com.apple.mdm.plist"
        touch "$settings_dir/.cloudConfigProfileInstalled" \
              "$settings_dir/.cloudConfigRecordNotFound"
        echo -e "${GREEN}Cleared activation records in $settings_dir${NC}"
    fi
}

# ---------------------------------------------------------------
# Deeper MDM state cleanup
# ---------------------------------------------------------------
clear_mdm_state() {
    local data_root="$1"
    [ -z "$data_root" ] && return 0

    local paths=(
        "$data_root/private/var/db/ConfigurationProfiles/Store"
        "$data_root/private/var/db/ManagedClient"
        "$data_root/Library/Managed Preferences"
        "$data_root/var/root/Library/Preferences/com.apple.mdmclient.plist"
        "$data_root/Library/Preferences/com.apple.ManagedClient.plist"
    )
    local p
    for p in "${paths[@]}"; do
        if [ -e "$p" ]; then
            echo -e "${BLUE}Removing: $p${NC}"
            rm -rf "$p"
        fi
    done
}

# ---------------------------------------------------------------
# The shared "Safety Guards"
# ---------------------------------------------------------------
apply_mdm_guards() {
    if [ -z "$DATA_VOL" ]; then
        echo -e "${RED}Data volume not found. Cannot apply guards.${NC}"
        return 1
    fi

    echo -e "${BLUE}Targeting Data Volume: $DATA_VOL${NC}"

    # 1. Hosts block (idempotent)
    HOSTS_TARGET=$(find_hosts_target)
    if [ -z "$HOSTS_TARGET" ]; then
        echo -e "${RED}WARNING: Could not locate a writable hosts file.${NC}"
    else
        TMP=$(mktemp)
        awk '/# >>> MDM & ACTIVATION BLOCKS >>>/{skip=1;next}
             /# <<< MDM & ACTIVATION BLOCKS <<</{skip=0;next}
             !skip' "$HOSTS_TARGET" > "$TMP"
        {
            echo ""
            echo "# >>> MDM & ACTIVATION BLOCKS >>>"
            for d in "${DOMAINS[@]}"; do echo "0.0.0.0 $d"; done
            for d in "${DOMAINS[@]}"; do echo ":: $d"; done
            echo "# <<< MDM & ACTIVATION BLOCKS <<<"
        } >> "$TMP"
        cat "$TMP" > "$HOSTS_TARGET"
        chmod 644 "$HOSTS_TARGET"
        chown root:wheel "$HOSTS_TARGET"
        rm -f "$TMP"
        echo -e "${GREEN}Blocked MDM hostnames in $HOSTS_TARGET${NC}"
    fi

    # 2. Clear flags & state
    clear_recovery_flags "$DATA_VOL/private/var/db/ConfigurationProfiles/Settings"
    clear_mdm_state "$DATA_VOL"

    # 3. Drop mdm_shield.sh for the post-boot pass
    local SHARED_DIR="$DATA_VOL/Users/Shared"
    mkdir -p "$SHARED_DIR"
    
    cat << 'SHIELD_EOF' > "$SHARED_DIR/mdm_shield.sh"
#!/bin/bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Elevating to root..."
    exec sudo "$0" "$@"
fi

CONSOLE_USER=$(stat -f "%Su" /dev/console)
TARGET_UID=$(id -u "$CONSOLE_USER" 2>/dev/null || echo "${SUDO_UID:-502}")

HOSTS_FILE="/etc/hosts"
MARKER_BEGIN="# >>> MDM & ACTIVATION BLOCKS >>>"
MARKER_END="# <<< MDM & ACTIVATION BLOCKS <<<"

DOMAINS=(
    "iprofiles.apple.com"
    "mdmenrollment.apple.com"
    "deviceenrollment.apple.com"
    "albert.apple.com"
    "gdmf.apple.com"
    "axm-adm-enroll.apple.com"
    "axm-adm-mdm.apple.com"
    "axm-adm-scep.apple.com"
    "configuration.apple.com"
)

SYSTEM_SERVICES=(
    "system/com.apple.ManagedClient.enroll"
    "system/com.apple.ManagedClient.cloudconfigurationd"
)

GUI_SERVICES=(
    "gui/${TARGET_UID}/com.apple.ManagedClientAgent.agent"
    "gui/${TARGET_UID}/com.apple.ManagedClientAgent.enrollagent"
)

echo "=== 1. Updating /etc/hosts (IPv4 & IPv6) ==="
TMP_HOSTS=$(mktemp)
awk -v b="$MARKER_BEGIN" -v e="$MARKER_END" '
    $0 == b { skip=1; next }
    $0 == e { skip=0; next }
    !skip { print }
' "$HOSTS_FILE" > "$TMP_HOSTS"

sed -i '' -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$TMP_HOSTS" 2>/dev/null || true

{
    echo ""
    echo "$MARKER_BEGIN"
    echo "# IPv4 Loopback Blocks"
    for domain in "${DOMAINS[@]}"; do echo "0.0.0.0 $domain"; done
    echo ""
    echo "# IPv6 Loopback Blocks"
    for domain in "${DOMAINS[@]}"; do echo ":: $domain"; done
    echo "$MARKER_END"
} >> "$TMP_HOSTS"

cat "$TMP_HOSTS" > "$HOSTS_FILE"
chmod 644 "$HOSTS_FILE"
chown root:wheel "$HOSTS_FILE"
rm -f "$TMP_HOSTS"
echo "Hosts file updated cleanly."

echo ""
echo "=== 2. Flushing DNS Cache ==="
dscacheutil -flushcache
killall -HUP mDNSResponder 2>/dev/null || true
echo "DNS resolver cache flushed."

echo ""
echo "=== 3. Disabling System MDM Daemons ==="
for svc in "${SYSTEM_SERVICES[@]}"; do
    launchctl disable "$svc" 2>/dev/null || true
    echo "Disabled: $svc"
done

echo ""
echo "=== 4. Disabling GUI Nag Agents (UID: $TARGET_UID) ==="
for svc in "${GUI_SERVICES[@]}"; do
    launchctl disable "$svc" 2>/dev/null || true
    echo "Disabled: $svc"
done

killall followupd 2>/dev/null || true

echo ""
echo "=== 5. Verification Audit ==="
echo "[DNS Resolution Check - albert.apple.com]"
dscacheutil -q host -a name albert.apple.com | grep -E "ip_address|ipv6_address" || echo "WARNING: DNS check returned empty"

echo ""
echo "[Disabled System Daemons]"
launchctl print-disabled system | grep -E "ManagedClient|cloudconfigurationd" || echo "WARNING: System overrides not found"

echo ""
echo "[Disabled GUI Agents (UID $TARGET_UID)]"
launchctl print-disabled "gui/${TARGET_UID}" | grep -E "ManagedClient" || echo "WARNING: GUI overrides not found"

echo ""
echo "[System Status]"
csrutil status
profiles status -type enrollment 2>/dev/null || true
echo "Done."
SHIELD_EOF

    chmod 755 "$SHARED_DIR/mdm_shield.sh"
    chown root:wheel "$SHARED_DIR/mdm_shield.sh"
    
    if [ -f "$SHARED_DIR/mdm_shield.sh" ]; then
        echo -e "${GREEN}Verified: Created executable at $SHARED_DIR/mdm_shield.sh${NC}"
    else
        echo -e "${RED}ERROR: Failed to create mdm_shield.sh at $SHARED_DIR!${NC}"
    fi
}

# ---------------------------------------------------------------
# MENU LOOP
# ---------------------------------------------------------------
select opt in "${options[@]}"; do
    case $opt in
    "Bypass on Recovery")
        echo -e "${GREEN}Bypass on Recovery${NC}"

        detect_volumes
        if [ -z "$DATA_VOL" ]; then
            echo -e "${RED}Data volume not found under /Volumes.${NC}"
            echo -e "${RED}If your Mac uses FileVault, please open Disk Utility, unlock the Macintosh HD - Data volume, and try again.${NC}"
            break
        fi

        echo -e "${GREEN}Create New User Account${NC}"
        echo -e "${BLUE}Press Enter to proceed; empty inputs will use the default values.${NC}"

        echo -e "Enter Full Name (Default: MAC):"
        read realName
        realName="${realName:=MAC}"

        echo -e "${BLUE}Enter Username ${RED}(NO SPACES OR ACCENTS)${GREEN} (Default: MAC):${NC}"
        read username
        username="${username:=MAC}"

        echo -e "${BLUE}Enter Password (Default: 1234):${NC}"
        read passw
        passw="${passw:=1234}"

        dscl_path="$DATA_VOL/private/var/db/dslocal/nodes/Default"
        echo -e "${GREEN}Creating user account...${NC}"

        dscl -f "$dscl_path" localhost -create "/Local/Default/Users/$username"
        dscl -f "$dscl_path" localhost -create "/Local/Default/Users/$username" UserShell "/bin/zsh"
        dscl -f "$dscl_path" localhost -create "/Local/Default/Users/$username" RealName "$realName"
        dscl -f "$dscl_path" localhost -create "/Local/Default/Users/$username" UniqueID "501"
        dscl -f "$dscl_path" localhost -create "/Local/Default/Users/$username" PrimaryGroupID "20"

        mkdir -p "$DATA_VOL/Users/$username"
        dscl -f "$dscl_path" localhost -create "/Local/Default/Users/$username" NFSHomeDirectory "/Users/$username"
        dscl -f "$dscl_path" localhost -passwd "/Local/Default/Users/$username" "$passw"
        dscl -f "$dscl_path" localhost -append "/Local/Default/Groups/admin" GroupMembership "$username"

        # Mark Setup Assistant as complete
        touch "$DATA_VOL/private/var/db/.AppleSetupDone"

        # Apply all the safety guards
        apply_mdm_guards

        echo "----------------------"
        echo -e "${GREEN}Next steps after reboot:${NC}"
        echo -e "${BLUE}1. Create your permanent Admin account in System Settings, reboot into it, and delete the temporary account.${NC}"
        echo -e "${BRIGHT_YELLOW}2. Run: sudo /Users/Shared/mdm_shield.sh${NC}"
        break
        ;;

    "Disable Notification (Recovery)")
        echo -e "${GREEN}Disable Notification & Apply MDM Guards (Recovery)${NC}"
        
        detect_volumes
        if [ -z "$DATA_VOL" ]; then
            echo -e "${RED}Data volume not found under /Volumes.${NC}"
            echo -e "${RED}If your Mac uses FileVault, please open Disk Utility, unlock the Macintosh HD - Data volume, and try again.${NC}"
            break
        fi

        # Apply all the safety guards WITHOUT creating a user
        apply_mdm_guards

        echo "----------------------"
        echo -e "${GREEN}Next steps (if not already done):${NC}"
        echo -e "${BLUE}Reboot, log into your admin account, open terminal, run: ${NC}"
        echo -e "${BRIGHT_YELLOW}sudo /Users/Shared/mdm_shield.sh${NC}"
        break
        ;;

    "Check Target Volume Status")
        detect_volumes
        if [ -z "$DATA_VOL" ]; then
            echo -e "${RED}Data volume not found under /Volumes.${NC}"
            break
        fi
        echo ""
        echo -e "${GREEN}=== Target Volume Status ($DATA_VOL) ===${NC}"
        echo ""
        echo "[ConfigurationProfiles/Settings]"
        ls -la "$DATA_VOL/private/var/db/ConfigurationProfiles/Settings" 2>/dev/null || echo "  Not present"
        echo ""
        echo "[ConfigurationProfiles/Store (DEP record)]"
        ls -la "$DATA_VOL/private/var/db/ConfigurationProfiles/Store" 2>/dev/null || echo "  Not present"
        echo ""
        echo "[ManagedClient]"
        ls -la "$DATA_VOL/private/var/db/ManagedClient" 2>/dev/null || echo "  Not present"
        echo ""
        echo "[.AppleSetupDone]"
        if [ -f "$DATA_VOL/private/var/db/.AppleSetupDone" ]; then
            echo "  Present — Setup Assistant will be skipped"
        else
            echo "  Missing — Setup Assistant will run on next boot"
        fi
        echo ""
        echo "[hosts MDM block]"
        H=$(find_hosts_target)
        if [ -n "$H" ]; then
            grep -A25 "MDM & ACTIVATION BLOCKS" "$H" 2>/dev/null || echo "  No block found in $H"
        else
            echo "  hosts file not found on the mounted target"
        fi
        echo ""
        echo "[MDM-related users]"
        dscl -f "$DATA_VOL/private/var/db/dslocal/nodes/Default" localhost -list /Local/Default/Users 2>/dev/null \
            | grep -E "^_|_mdm|_mbsetup" || echo "  None found"
        break
        ;;

    "Quit")
        echo "Exiting."
        break
        ;;

    *)
        echo "Invalid option: $REPLY"
        ;;
    esac
done
