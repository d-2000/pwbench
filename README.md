# pwbench — PassWall2 Node Benchmark for OpenWrt

**Version / نسخه:** `2.5.3-r5` (work snapshot, 2026-12-03 / اسنپ‌شات کاری)
**Language / زبان:** [English](#english) · [فارسی](#فارسی)

> ⚠️ **Status / وضعیت:** This is a **work snapshot, not a release.** It passes the mock test suites in the dev environment but has **not** been tested on a real router or a real speed-test provider yet. Do not run it on a production router without your own backup.
> این یک **اسنپ‌شات کاری** است، نه نسخهٔ نهایی. تست‌های mock در محیط توسعه موفق بوده‌اند، اما هنوز روی روتر واقعی یا Provider واقعی آزموده نشده است. پیش از نصب روی روتر اصلی حتماً نسخهٔ پشتیبان بگیرید.

---

## English

### What is it?
pwbench is a LuCI-based tool for OpenWrt that benchmarks and compares the **PassWall2** proxy nodes on a router. It runs tests in stages through a controlled queue, measures router resource usage, keeps history, and ranks nodes by score. It is not VLESS-specific; it targets any node type PassWall2 supports.

### Main features
- **Staged benchmark** (quick → mid → full) with a controlled queue and parallel workers.
- **Scoring** from latency, reliability, and transfer speed; validity flags mark suspicious speed results instead of hiding them.
- **Standalone WAN Baseline tab** (new in 2.5.x): measures real WAN capacity independently of PassWall2, with a conservative *Direct Proof* that the test path really bypasses the proxy (routing rules, `table 999`, nftables/iptables output chains are checked recursively; unknown things fail closed).
- **WAN-aware admission:** a valid baseline (≤ 30 min old, same provider signature, Direct Proof re-checked) is required; a one-shot 5-minute manual override can be used for admission only — never for scoring.
- **Scheduler** with low-traffic hours, traffic estimates and explicit warning acknowledgement; skips with a recorded reason when no valid baseline exists.
- **Subscription management** through PassWall2's own `subscribe.lua` (pwbench never edits `/etc/config/passwall2` directly), with mandatory atomic backups.
- **History, search, filters, diagnostics** (a redacted diagnostic report: no links, tokens, passwords, UUIDs or public IPs), notifications (Telegram etc., off by default).
- **Safety:** transactional settings save with crash recovery, atomic file writes, lifecycle lock, backup / rollback / uninstall scripts.

### Repository layout
| Path | Purpose |
|---|---|
| `install.sh` | Installer (run as root on the router). Does not start any test; keeps existing settings/history. |
| `update.sh` | Install/update from GitHub (see below); runs `install.sh` of the downloaded package. |
| `etc/pwbench/` | Engine and helpers: `engine.sh`, `worker.sh`, `runner.sh`, `wan.sh`, `wan-baseline.sh`, `schedule.sh`, `subupdate.sh`, `diag.sh`, `notify.sh`, `rollback.sh`, `uninstall.sh`, defaults and profiles |
| `usr/lib/lua/luci/controller/pwbench.lua` | LuCI controller (routes / API) |
| `usr/lib/lua/luci/view/pwbench/main.htm` | Web UI |
| `tests/` | Mock regression suites (`run.sh`, WAN tests, runner test, Lua route/transaction tests, UI smoke) |
| `CHANGES-*.txt` | Per-version change logs (1.6.1 → 2.5.3) |
| `*_FA.md` | Persian project docs: README, spec, roadmap, decisions (D-001…D-024), troubleshooting, backup/restore, next-session notes |
| `VERSION` | `2.5.3-r5` |

### Target environment
Developed for Google WiFi (Gale), ipq40xx / ARMv7, **OpenWrt 25.12.x** (`apk`), BusyBox `ash`/`awk`, LuCI, PassWall2. Other targets are untested.

### Install / upgrade
```sh
# copy the folder to the router (e.g. with scp -O or WinSCP), then on the router:
cd pwbench
sh install.sh
rm -f /tmp/luci-indexcache && /etc/init.d/uhttpd restart
```
Take an independent backup first — see [`BACKUP_RESTORE_FA.md`](BACKUP_RESTORE_FA.md):
```sh
B="/root/pwbench-backup-$(date +%Y%m%d_%H%M%S).tar.gz"
tar -czf "$B" -C / etc/pwbench usr/lib/lua/luci/controller/pwbench.lua usr/lib/lua/luci/view/pwbench etc/crontabs/root etc/sysupgrade.conf
```
> The backup may contain a notification token if you saved one. Keep it private.

### Install / update straight from GitHub (recommended)
`update.sh` downloads this repository, checks it, and runs the package's own `install.sh` (which stops a running benchmark, backs up every file it replaces, and keeps your config, `wan.conf`, `notify.conf` and profiles). Nothing is started.
```sh
# first time, on the router as root (needs curl and ca-bundle: apk add curl ca-bundle)
curl -fsSL -o /tmp/pwbench-update.sh https://raw.githubusercontent.com/d-2000/pwbench/HEAD/update.sh
sh /tmp/pwbench-update.sh                 # shows installed vs available version, asks, installs
rm -f /tmp/luci-indexcache && /etc/init.d/uhttpd restart

# every later update (the updater keeps a copy in /etc/pwbench, which survives sysupgrade)
sh /etc/pwbench/update.sh --check         # only report
sh /etc/pwbench/update.sh                 # install the newest version
```
| Option | Meaning |
|---|---|
| `--check` | report whether an update exists; never installs |
| `--yes` | do not ask (required when not run from a terminal) |
| `--ref <ref>` | branch, tag or full commit id (default: the default branch). Pin a reviewed commit on the shop router. |
| `--file <tar.gz>` | install a tarball you copied to the router yourself (no network) |
| `--proxy <url>` | proxy for curl, e.g. `socks5h://127.0.0.1:1080`, if GitHub is not reachable directly |
| `--force` | reinstall even if this exact version/commit is installed |

Restore the previous files with `sh /etc/pwbench/rollback.sh`. The updater runs repository code as root, so only point it at your own repository and prefer a tag or commit (`--ref`) over the moving default branch for the shop router. Not yet exercised on a real router (mock tests only).

### Run the tests (dev machine)
```sh
sh tests/run.sh          # full suite (set LUA / LUAC to also run the Lua checks)
```
Last recorded results in the working copy: 80 core tests (84 with Lua), 66 WAN tests, 4 runner tests, 47 Lua route checks; settings transaction (commit / rollback / crash recovery) OK. **Not yet run:** UI smoke (needs `jsdom`), real provider, real router, BusyBox-awk run after the last fix.

### Known open items (see `ROADMAP_FA.md`, `NEXT_SESSION_FA.md`)
- Validate the nftables Direct-Proof parser against a full read-only `nft -a list ruleset` from the real router.
- Real upgrade 2.5.2 → 2.5.3 on OpenWrt, LuCI/permission checks, real Lua 5.1.
- End-to-end test of the one-shot override (UI → engine).
- Browser-based providers (Ookla, nPerf, TestSpeed.ir) are intentionally **not** treated as direct baselines without a documented API/CLI; a LibreSpeed-compatible backend is the supported route for local servers.

### Ground rules of the project
No changes to the user's router or PassWall2 settings/subscriptions without explicit permission; stability, ARMv7/OpenWrt compatibility, backup/rollback and regression tests come before new features. Details in [`PROJECT_SPEC_FA.md`](PROJECT_SPEC_FA.md) and [`DECISIONS_FA.md`](DECISIONS_FA.md).

### Provenance
Imported from `pwbench-v2_5_3-r4-work-snapshot-20261202.tar.gz`
SHA-256 `727c3fac41b7533ec03242c01dbe1e02681de8524d6f02be76c6f6d17990caa5`.
No credentials were found in the files (notification config ships empty).

### License
No license has been chosen yet. Until one is added, all rights are reserved by the author.

---

## فارسی

### این پروژه چیست؟
pwbench یک ابزار مبتنی بر LuCI برای OpenWrt است که نودهای پراکسی **PassWall2** را روی روتر Benchmark و مقایسه می‌کند. تست‌ها مرحله‌ای و با صف کنترل‌شده اجرا می‌شوند، مصرف منابع روتر سنجیده می‌شود، تاریخچه نگهداری می‌شود و نودها امتیازدهی و رتبه‌بندی می‌شوند. ابزار فقط مخصوص VLESS نیست و هر نوع نودی که PassWall2 پشتیبانی کند را هدف می‌گیرد.

### قابلیت‌های اصلی
- **Benchmark مرحله‌ای** (سریع ← میانی ← کامل) با صف کنترل‌شده و Workerهای موازی.
- **امتیازدهی** بر اساس تأخیر، پایداری و سرعت انتقال؛ سرعت‌های مشکوک با پرچم اعتبار مشخص می‌شوند و حذف نمی‌شوند.
- **تب مستقل WAN Baseline:** ظرفیت واقعی WAN را مستقل از PassWall2 اندازه می‌گیرد و با **Direct Proof** محافظه‌کارانه ثابت می‌کند که مسیر تست واقعاً از پراکسی عبور نمی‌کند (ruleهای مسیریابی، جدول ۹۹۹، زنجیره‌های خروجی nftables/iptables به‌صورت بازگشتی بررسی می‌شوند؛ هر چیز ناشناخته fail-closed است).
- **پذیرش WAN-aware:** Baseline معتبر لازم است (حداکثر ۳۰ دقیقه، Provider یکسان، Direct Proof مجدد). Override دستی پنج‌دقیقه‌ای و یک‌بارمصرف فقط برای Admission است، نه برای امتیازدهی.
- **زمان‌بندی (Schedule)** در ساعات کم‌مصرف، با برآورد ترافیک و تأیید صریح هشدار؛ بدون Baseline معتبر با ثبت علت Skip می‌شود.
- **مدیریت اشتراک‌ها** از طریق `subscribe.lua` خود PassWall2 (pwbench هرگز `/etc/config/passwall2` را مستقیم ویرایش نمی‌کند) همراه با پشتیبان‌گیری اتمیک اجباری.
- **تاریخچه، جست‌وجو، فیلتر، گزارش تشخیصی** (بدون لینک، توکن، رمز، UUID و IP عمومی) و اعلان‌ها (تلگرام و غیره؛ پیش‌فرض خاموش).
- **ایمنی:** ذخیرهٔ تراکنشی تنظیمات با بازیابی پس از قطع برق، نوشتن اتمیک فایل‌ها، قفل چرخهٔ عمر، اسکریپت‌های Backup / Rollback / Uninstall.

### ساختار مخزن
| مسیر | کاربرد |
|---|---|
| `install.sh` | نصب‌کننده (روی روتر با root). هیچ تستی را اجرا نمی‌کند و تنظیمات/تاریخچهٔ موجود را حفظ می‌کند. |
| `update.sh` | نصب/به‌روزرسانی از GitHub (پایین‌تر)؛ `install.sh` بستهٔ دانلودشده را اجرا می‌کند. |
| `etc/pwbench/` | موتور و اسکریپت‌های کمکی (`engine.sh`، `worker.sh`، `runner.sh`، `wan.sh`، `wan-baseline.sh`، `schedule.sh`، `subupdate.sh`، `diag.sh`، `notify.sh`، `rollback.sh`، `uninstall.sh`) و پروفایل‌ها و مقادیر پیش‌فرض |
| `usr/lib/lua/luci/controller/pwbench.lua` | کنترلر LuCI (مسیرها و API) |
| `usr/lib/lua/luci/view/pwbench/main.htm` | رابط کاربری وب |
| `tests/` | تست‌های رگرسیون mock (اصلی، WAN، runner، Lua، UI smoke) |
| `CHANGES-*.txt` | تغییرات هر نسخه (از ۱.۶.۱ تا ۲.۵.۳) |
| `*_FA.md` | مستندات فارسی: README، مشخصات پروژه، نقشه راه، دفتر تصمیمات (D-001 تا D-024)، عیب‌یابی، پشتیبان‌گیری، یادداشت نشست بعدی |
| `VERSION` | `2.5.3-r5` |

### محیط هدف
توسعه‌یافته برای Google WiFi (Gale)، ipq40xx / ARMv7، **OpenWrt 25.12.x** (مدیر بستهٔ `apk`)، BusyBox (`ash`/`awk`)، LuCI و PassWall2. سایر سخت‌افزارها آزمایش نشده‌اند.

### نصب و ارتقا
```sh
# پوشه را به روتر منتقل کنید (scp -O یا WinSCP) و روی روتر:
cd pwbench
sh install.sh
rm -f /tmp/luci-indexcache && /etc/init.d/uhttpd restart
```
پیش از نصب، پشتیبان مستقل بگیرید (راهنما: [`BACKUP_RESTORE_FA.md`](BACKUP_RESTORE_FA.md)). اگر توکن اعلان ذخیره کرده باشید، داخل پشتیبان قرار می‌گیرد؛ فایل را محرمانه نگه دارید.

### نصب و به‌روزرسانی مستقیم از GitHub (پیشنهادی)
`update.sh` این مخزن را دانلود و بررسی می‌کند و بعد `install.sh` خود بسته را اجرا می‌کند؛ یعنی بنچمارک در حال اجرا را متوقف می‌کند، از هر فایلِ جایگزین‌شده پشتیبان می‌گیرد و تنظیمات (`config`، `wan.conf`، `notify.conf`، پروفایل‌ها) را نگه می‌دارد. هیچ تستی شروع نمی‌شود.
```sh
# بار اول، روی روتر با root (نیاز به curl و ca-bundle: apk add curl ca-bundle)
curl -fsSL -o /tmp/pwbench-update.sh https://raw.githubusercontent.com/d-2000/pwbench/HEAD/update.sh
sh /tmp/pwbench-update.sh                 # نسخهٔ نصب‌شده و موجود را نشان می‌دهد، می‌پرسد و نصب می‌کند
rm -f /tmp/luci-indexcache && /etc/init.d/uhttpd restart

# هر بار بعد (نسخه‌ای از updater داخل /etc/pwbench می‌ماند و با sysupgrade حفظ می‌شود)
sh /etc/pwbench/update.sh --check         # فقط گزارش
sh /etc/pwbench/update.sh                 # نصب جدیدترین نسخه
```
گزینه‌ها: `--check` (فقط گزارش)، `--yes` (بدون پرسش؛ بیرون از ترمینال لازم است)، `--ref <ref>` (شاخه، تگ یا شناسهٔ کامل کامیت؛ برای روتر مغازه یک کامیت بررسی‌شده را ثابت کنید)، `--file <tar.gz>` (نصب از فایلی که خودتان روی روتر گذاشته‌اید، بدون شبکه)، `--proxy <url>` (پروکسی curl مثل `socks5h://127.0.0.1:1080` وقتی GitHub مستقیم در دسترس نیست)، `--force` (نصب مجدد).

بازگشت به فایل‌های قبلی: `sh /etc/pwbench/rollback.sh`. updater کد مخزن را با root اجرا می‌کند؛ پس فقط به مخزن خودتان وصلش کنید و روی روتر مغازه به‌جای شاخهٔ متحرک، تگ یا کامیت ثابت (`--ref`) بگذارید. هنوز روی روتر واقعی آزموده نشده (فقط تست mock).

### اجرای تست‌ها (روی سیستم توسعه)
```sh
sh tests/run.sh
```
آخرین نتایج ثبت‌شده در کپی کاری: ۸۰ تست اصلی (۸۴ با Lua)، ۶۶ تست WAN، ۴ تست runner، ۴۷ بررسی Lua routes؛ تراکنش تنظیمات (commit / rollback / بازیابی پس از crash) موفق. **هنوز انجام نشده:** UI smoke (نیازمند `jsdom`)، Provider واقعی، روتر واقعی، و اجرای BusyBox awk پس از آخرین اصلاح.

### موارد باز (جزئیات در `ROADMAP_FA.md` و `NEXT_SESSION_FA.md`)
- تطبیق parser مربوط به nftables در Direct Proof با خروجی کامل و read-only دستور `nft -a list ruleset` روتر واقعی.
- ارتقای واقعی از ۲.۵.۲ به ۲.۵.۳ روی OpenWrt، بررسی LuCI و مجوزها، و Lua 5.1 واقعی.
- تست سرتاسری Override یک‌بارمصرف (UI تا Engine).
- سایت‌های مرورگری Ookla، nPerf و TestSpeed.ir بدون API/CLI مستند عمداً به‌عنوان Baseline مستقیم پذیرفته نمی‌شوند؛ برای سرور داخلی می‌توان از Backend سازگار با LibreSpeed استفاده کرد.

### اصول پروژه
بدون اجازهٔ صریح، هیچ تغییری در روتر یا تنظیمات/اشتراک‌های PassWall2 انجام نمی‌شود؛ پایداری، سازگاری ARMv7/OpenWrt، Backup/Rollback و تست رگرسیون بر قابلیت جدید مقدم‌اند. جزئیات: [`PROJECT_SPEC_FA.md`](PROJECT_SPEC_FA.md) و [`DECISIONS_FA.md`](DECISIONS_FA.md).

### منشأ فایل‌ها
از آرشیو `pwbench-v2_5_3-r4-work-snapshot-20261202.tar.gz` با SHA-256
`727c3fac41b7533ec03242c01dbe1e02681de8524d6f02be76c6f6d17990caa5` وارد شده است.
در فایل‌ها هیچ اعتبارنامه‌ای پیدا نشد (فایل پیکربندی اعلان خالی است).

### مجوز
هنوز مجوزی انتخاب نشده است؛ تا افزودن مجوز، همهٔ حقوق نزد نویسنده محفوظ است.
