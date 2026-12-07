#!/usr/bin/env python3
"""Export One UI's active SIM/eSIM APNs from telephony.db into NetworkManager keyfiles
and a small sim-meta.txt file for oneos-mm (is_esim flag + carrier label).
Runs once per Linux session in guest.sh and removes the temporary telephony.db copy."""

import hashlib
import os
import sqlite3
import sys

RUN = "/run/x400-radio"
DB = os.path.join(RUN, "telephony.db")
NM_DIR = "/etc/NetworkManager/system-connections"
META_OUT = os.path.join(RUN, "sim-meta.txt")

def make_uuid(seed: str) -> str:
    h = hashlib.md5(seed.encode("utf-8")).hexdigest()
    return f"{h[0:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"

def pick_apn(cur, numeric: str):
    rows = cur.execute(
        """SELECT name, apn, user, password, protocol, roaming_protocol, current
           FROM carriers
           WHERE numeric = ? AND apn IS NOT NULL AND apn != ''
             AND (type LIKE '%default%' OR type = '*' OR type = '')
           ORDER BY COALESCE(current, 0) DESC, _id ASC""",
        (numeric,),
    ).fetchall()
    if not rows:
        return None
    for r in rows:
        if r[6] == 1:
            return r
    return rows[0]

def main():
    wlan_table = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1].isdigit() else "1044"
    if not os.path.isfile(DB):
        return 0

    meta_lines = []
    try:
        con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
        cur = con.cursor()
        sims = cur.execute(
            """SELECT sim_id, icc_id, display_name, carrier_name, mcc_string, mnc_string,
                      COALESCE(is_embedded, 0), COALESCE(data_roaming, 0)
               FROM siminfo WHERE sim_id >= 0 ORDER BY sim_id ASC"""
        ).fetchall()

        os.makedirs(NM_DIR, mode=0o700, exist_ok=True)
        for sim_id, iccid, disp, carrier, mcc, mnc, is_esim, roaming in sims:
            if sim_id < 0 or sim_id > 1:
                continue
            numeric = f"{mcc or ''}{mnc or ''}"
            label = (carrier or disp or f"SIM {sim_id + 1}").strip()
            meta_lines.append(f"{sim_id}\t{int(bool(is_esim))}\t{label}\n")

            apn_row = pick_apn(cur, numeric) if numeric else None
            if not apn_row:
                continue
            _, apn, user, passwd, proto, rproto, _ = apn_row
            conn_id = f"{label} (SIM {sim_id + 1})" if not is_esim else f"{label} (eSIM {sim_id + 1})"
            uuid = make_uuid(f"oneos-s25-cellular-slot{sim_id}-{numeric}-{apn}")
            path = os.path.join(NM_DIR, f"s25-cellular-slot{sim_id}.nmconnection")

            # Do not clobber a user-customized connection if one already exists with same filename
            lines = [
                "[connection]",
                f"id={conn_id}",
                f"uuid={uuid}",
                "type=gsm",
                f"interface-name=oneos-ril{sim_id}",
                "autoconnect=false",
                "",
                "[gsm]",
                f"apn={apn}",
            ]
            if user:
                lines.append(f"username={user}")
            if passwd:
                lines.append(f"password={passwd}")
            if not roaming:
                lines.append("home-only=true")
            else:
                lines.append("home-only=false")
            lines += [
                "",
                "[ipv4]",
                "method=auto",
                f"route-table={wlan_table}",
                "",
                "[ipv6]",
                "method=auto" if (proto or "").upper() != "IP" else "method=disabled",
                f"route-table={wlan_table}",
                "",
            ]
            with open(path, "w", encoding="utf-8") as f:
                f.write("\n".join(lines))
            os.chmod(path, 0o600)
            print(f"cellular: seeded {conn_id} -> apn={apn} roaming={bool(roaming)}")
        con.close()
    except Exception as e:
        print(f"cellular: seed warning: {e}", file=sys.stderr)
    finally:
        if meta_lines:
            with open(META_OUT, "w", encoding="utf-8") as f:
                f.writelines(meta_lines)
            os.chmod(META_OUT, 0o600)
        try:
            os.remove(DB)
        except OSError:
            pass
    return 0

if __name__ == "__main__":
    sys.exit(main())
