# Script BIND9

<p align="center">
  <img src="https://img.shields.io/badge/Built%20with-Bash-1f425f?style=for-the-badge">
  <img src="https://img.shields.io/badge/License-MIT-green?style=for-the-badge">
  <img src="https://img.shields.io/badge/BIND9-DNS-blue?style=for-the-badge">
  <img src="https://img.shields.io/badge/OS-Debian%2FUbuntu-yellow?style=for-the-badge">
</p>

---
## About this script

These Bash scripts automate the **installation** and **configuration** of a **BIND9 DNS server** on Debian/Ubuntu systems. They set up forward and reverse zones, add DNS records, check the configuration (with automatic rollback on error) and restart the service. Perfect for quick deployment in local or testing environments.

## 📦 Features

- Automatic installation of BIND9 and required tools (`bind9-utils`, `dig`)
- Input validation (domain name, hostname, IPv4 addresses)
- Creation of forward and reverse zone files (date-based serial `YYYYMMDDNN`)
- Addition of custom A and PTR records (unlimited, short name or FQDN accepted)
- Configurable DNS forwarders
- Recursion and queries restricted to the local network (no open resolver)
- Configuration syntax check (`named-checkconf` / `named-checkzone`)
- Timestamped backups and **automatic restore** if a check fails
- BIND9 service enablement and restart (`named` or `bind9` service detected automatically)
- Hosts file update (`/etc/hosts`) with main entry
- DNS resolution test (forward and reverse) at the end
- `update_dns` script: adds records later, detects duplicates/conflicts, picks the right reverse zone, increments the zone serial and reloads BIND (`rndc reload`)
  
## 📋 Requirements

- A fresh **Debian/Ubuntu** server
- Root privileges (`sudo`)
- Internet access

---

## 🚀 How to Use

1. **Clone the repository:**

   ```bash
   git clone https://github.com/Shaikos/ScriptBIND9.git
   cd ScriptBIND9
   ```

2. **Make the scripts executable:**

   ```bash
   chmod +x install_bind9_en.sh update_dns_en.sh
   ```

3. **Run the script as root:**

   ```bash
   sudo ./install_bind9_en.sh
   ```
   *(or `install_bind9_fr.sh` for the French version)*

4. **Follow the prompts:**
   - Enter the **domain name** (e.g., `example.local`)
   - Enter the **main hostname** (e.g., `ns1`)
   - Enter the **IP address** of the DNS server (defaults to the machine's first IP)
   - Enter the **DNS forwarders** (default: `8.8.8.8 1.1.1.1`)
   - *(Optional)* Add additional **A** and **PTR** records (leave the IP empty to finish)

5. **Verify the installation:**
   - Use `dig` or `nslookup` to test DNS resolution
   - Check BIND9 status:

     ```bash
     sudo systemctl status named   # or bind9 on older releases
     ```

6. **(Optional)** Configure your system to use the new DNS server:
   - Edit `/etc/resolv.conf` or set it via your network manager
7. **(Optional)**
   - You can easily add hosts by running:
     ```bash
     sudo ./update_dns_en.sh
     ```
     *(or `update_dns_fr.sh` for the French version)*
---

## 📝 Example

```
➡️  Enter the domain name (e.g., mydomain.local): mynetwork.local
➡️  Enter the main hostname (e.g., srv-dns): dns01
➡️  Enter the associated IP address (e.g., 192.168.0.10) [192.168.1.10]:
➡️  DNS forwarders (space separated) [8.8.8.8 1.1.1.1]:
📌 Adding additional records (A + PTR) in network 192.168.1.x
📝 [1] IP address: 192.168.1.20
➡️  Hostname or FQDN (e.g., web or web.mynetwork.local): web
...
✅ BIND9 DNS server successfully configured!
```

## 📋 Operating System Compatibility

| **OS**      | **Version** | **Compatibility**   |
|-------------|-------------|---------------------|
| **Debian**  | 10          | ⚠️ Not tested       |
| **Debian**  | 11          | ✅ Compatible       |
| **Debian**  | 12          | ✅ Compatible       |
| **Debian**  | 13          | ✅ Compatible       |
| **Ubuntu**  | 22.04       | ⚠️ Not tested       |
| **Ubuntu**  | 24.04       | ✅ Compatible       |
| **Ubuntu**  | 25.04       | ✅ Compatible       |
| **Ubuntu**  | 26.04       | ✅ Compatible       |

---

## 📁 Files Modified/Generated

- `/etc/bind/named.conf.options` (backup `*.bak.<timestamp>` created)
- `/etc/bind/named.conf.local` (backup `*.bak.<timestamp>` created, existing zones are replaced after confirmation)
- `/etc/bind/db.domain`
- `/etc/bind/db.reversezone`
- `/etc/hosts` (entry added if needed)

## 🔐 Security

Queries and recursion are limited to `localhost` and the server's local networks (`localnets`), and zone transfers are disabled. The scripts are still intended for **local** or **testing** use. For production environments, additional security configurations are strongly recommended (TSIG, views, logging, rate limiting, etc.).

---

## 📜 License

This project is open-source under the **MIT license**.  
Feel free to modify, improve, and share it!

---
