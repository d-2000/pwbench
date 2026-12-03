# ادامهٔ کار — pwbench 2.5.3

## نقطه شروع
- نسخهٔ پایهٔ توسعه از آرشیو ورودی ۲.۵.۳ استخراج شده و کپی کاری در `/mnt/data/pwbench-253-work/pwbench-v2.5.3-openwrt` است.
- آرشیو اصلی دست‌نخورده است؛ SHA256: `6355a5b4bb61acc1394b94b9c6f4d6f80d26ee2fd7543ca81b5c8dae0278f004`.
- هیچ تغییری روی روترهای کاربر انجام نشده و هیچ Baseline واقعی دوباره اجرا نشده است.

## اصلاحات تکمیلی پیاده‌سازی‌شده در کپی کاری
1. Direct Proof، Rule دقیق PassWall2 با `fwmark 0x50535732 lookup 999` را فقط در صورت وجود دقیقاً یک route با شکل `local default dev lo table 999 scope host` می‌پذیرد. Ruleهای دیگر، استفادهٔ مجدد از priority، routeهای اضافی یا جدول ۹۹۹ با ساختار متفاوت رد می‌شوند.
2. بررسی nftables از همهٔ chainهای دارای `hook output` شروع و jump/gotoها را بازگشتی دنبال می‌کند. dispatch عادی fw4 در صورت امن‌بودن زنجیره‌های مقصد مجاز است؛ mark/oif/iif rewrite، NAT، TPROXY، redirect، queue، diversion و مقصد ناشناخته fail-closed هستند.
3. ظرفیت Admission فقط برای جهت‌هایی لازم است که همان Run واقعاً در آن‌ها انتقال دارد؛ Upload صفر، ظرفیت Upload را در حالت `both` اجباری نمی‌کند.
4. الزام Baseline برای WAN-aware پس از parse شدن CLI اعمال می‌شود؛ `--wan-aware 0` اکنون می‌تواند مقدار config را برای همان Run خاموش کند. WAN-aware روشن همچنان Baseline را الزام می‌کند.
5. تشخیص WAN از ubus با JSON فشرده و فاصله‌دار سازگار شد.
6. Fixtureهای تست Direct Baseline، سناریوی Override بدون WAN، Baseline خاموش، نبود WAN و runner lock اصلاح شدند تا دقیقاً با سیاست و قرارداد curl/flock منطبق باشند.

## تست‌های انجام‌شده
- Full `tests/run.sh`: **۸۰ تست اصلی موفق**؛ همراه با ۶۶ تست WAN و ۴ تست runner در انتهای همان اجرا؛ پایان خروجی: `All 80 tests passed.` بدون `LUA`/`LUAC` و `All 84 tests passed.` وقتی هر دو تنظیم باشند (۴ بررسی Lua دیگر skip نمی‌شوند)
- WAN mock suite: **۶۶ تست موفق** با awk سیستم. (BusyBox awk پس از آخرین اصلاح در این محیط اجرا نشده؛ آخرین اجرای تأییدشده ۵۹/۵۹ پیش از افزودن ۳ تست جدید بود)
- Standalone WAN Baseline runner: **۴ سناریو موفق**؛ شامل موفقیت، cache reuse، lifecycle lock و Direct Proof ناموفق.
- Lua route tests با `texlua`: **۴۷ check موفق**.
- Settings transaction با `texlua`: commit، rollback و crash recovery موفق.
- بررسی bytecode/global-vs-local با `texluac`: هیچ local function مورد استفاده پیش از declaration پیدا نشد.
- `sh -n` برای تمام shell scriptها و install/test entrypointها: موفق.
- UI smoke با jsdom اجرا نشد؛ `jsdom` در محیط توسعه نصب نیست.
- در Full suite، چهار بررسی Lua به‌علت unset بودن `LUA`/`LUAC` به‌صورت skip ثبت شدند؛ syntax، local-function declaration، routeها و transactionها جداگانه با `texluac`/`texlua` اجرا و موفق شدند.
- هیچ Provider واقعی یا روتر فیزیکی تست نشده است.

## وضعیت فعلی و محدودیت‌ها
- اصلاح parser هنوز فقط در کپی کاری است؛ بستهٔ tar.gz جدید ساخته نشده است.
- آرشیو ورودی و روترهای واقعی دست‌نخورده‌اند.
- با وجود موفقیت تست‌های mock، لازم است parser روی snapshot کامل و read-only از `nft -a list ruleset` روتر خانه تطبیق داده شود؛ excerpt قبلی فقط chainهای مرتبط را نشان می‌داد.
- Baseline فعلی روتر همچنان fail می‌شود چون نسخهٔ نصب‌شدهٔ قبلی `additional_policy_rules` را به‌صورت کلی رد می‌کند؛ تا تأیید نهایی parser، از کاربر درخواست اجرای مجدد Baseline نکن.

## مرحله بعد
1. دریافت و بررسی خروجی کامل read-only از `nft -a list ruleset` و در صورت نیاز `ip -4 rule show` و `ip -4 route show table all`؛ هیچ تغییری در تنظیمات لازم نیست.
2. بررسی تطبیق nft parser با chainهای واقعی PassWall2/fw4؛ اگر امن بود، ساخت بستهٔ آزمایشی جدید روی کپی کاری.
3. پس از ساخت، بررسی محتویات tar.gz، hash، install/upgrade/rollback mock و فقط سپس درخواست اجازهٔ جداگانه برای تست کنترل‌شده روی روتر خانه.
4. Schedule خاموش بماند؛ هیچ نصب خودکاری انجام نشود.

## هشدار
نسخه هنوز Release نهایی نیست و نباید فعلاً روی روتر نصب شود. ثبات و تأیید مسیر مستقیم WAN مقدم بر ساخت/نصب بسته است.


## دریافت Snapshot2 و اصلاحات بعدی در نشست 2026-12-01
- خود آرشیو Snapshot2 دریافت و با SHA256 فایل همراه آن تطبیق داده شد: `5e76e8610d2f6be1552044666a9fa87dba6efc2cbb3692f7ca313ce39e44f98d`.
- کپی مستقل توسعه در `/mnt/data/pwbench-253-work/pwbench-v2.5.3-openwrt` ساخته شد. آرشیو دریافتی و Snapshot2 اصلی دست‌نخورده‌اند.
- پیش از اصلاحات جدید، Snapshot محافظ مستقل ساخته شد: `/mnt/data/pwbench-backups/pwbench-v2.5.3-work-snapshot-20261201T162800Z-prehardening.tar.gz`؛ SHA256: `ddb2b7cfd7afb7d707e0b0e7cf726ed61251443d46ee38a258e3305870ca8d18`.
- `wan_nft_output_unsafe` اکنون `meta oifname/iifname set` را نیز رد می‌کند.
- تابع تازهٔ `wan_iptables_output_unsafe`، chainهای OUTPUT را در همهٔ جدول‌های iptables-save و jump/gotoهای قابل‌دسترسی بازگشتی بررسی می‌کند؛ targetهای mark/connmark، NAT، TPROXY، route، SET، flow-offload، queue، named verdict map و targetهای ناشناخته fail-closed هستند.
- تست‌های جدید برای MARK مستقیم، CONNMARK تو‌در‌تو، مقصد ناشناخته، زنجیرهٔ امن ACCEPT و بازنویسی oifname، chain name دارای نقطه و target نوع FLOWOFFLOAD و named verdict map اضافه شدند. همچنین fixture ساختاری از چیدمان واقعی گزارش‌شدهٔ روتر (fw4 output dispatch، دو PassWall2 output hook با استثنای skgid، helperهای uncalled و prerouting diversion) اضافه شد. این fixture فقط بخش‌های مرتبط را بازسازی می‌کند و ادعای اجرای parser روی فایل خام کامل ۲۷۱۱ خطی نیست. توپولوژی hookهای فعال با خروجی کاربر تطبیق دارد؛ برای آزمون reachability، یک action ناامن مصنوعی در helper غیرقابل‌دسترسی قرار داده شده تا ثابت شود parser آن را تا وقتی از OUTPUT قابل‌دسترسی نشود رد نمی‌کند.
- WAN tests: **۶۶/۶۶** با awk سیستم موفق. (BusyBox awk پس از آخرین اصلاح در این محیط اجرا نشده؛ آخرین اجرای تأییدشده ۵۹/۵۹ پیش از افزودن ۳ تست جدید بود) Standalone runner: **۴/۴** موفق. Lua routes: **۴۷ check** موفق با texlua. Settings transaction: commit/rollback/crash recovery موفق با texlua.
- Full `tests/run.sh` پس از آخرین تغییرات و fixture نهایی با **۸۰ تست اصلی (۸۴ با LUA/LUAC) + ۶۶ تست WAN + ۴ تست standalone runner** موفق شد (WAN `62/62`, runner `4/4`).
- UI smoke با jsdom هنوز اجرا نشده (وابستگی موجود نیست). تست روی Provider واقعی و روتر واقعی انجام نشده است.
- مرحله بعد: بررسی نهایی diff و نگهداری Snapshot کاری؛ بستهٔ نصب Release ساخته یا نصب نشود تا امکان اجرای مستقیم parser روی فایل خام کامل ruleset و تست Provider/روتر واقعی با اجازهٔ کاربر فراهم شود.

- پس از Full suite، `texluac -p` و بررسی bytecode برای ۱۲۰ تابع local نیز موفق شدند؛ هیچ local function مورد استفاده پیش از declaration پیدا نشد. `jsdom` موجود نیست، بنابراین UI smoke اجرا نشده است.


## اصلاح iptables خالی (بازبینی ۲۰۲۶-۱۲-۰۱)
- خروجی خالی یا بدون OUTPUT از `iptables-save` (کد خروج صفر) دیگر Direct Proof را رد نمی‌کند؛ D-014. سه تست جدید اضافه شد.
- پیش از Release روی هر دو روتر اجرا شود: `command -v iptables-save && iptables-save | head` تا رفتار واقعی دیده شود.

## 2.5.3-r2 (۲۰۲۶-۱۲-۰۲)
- نصب روی روتر نشان داد `signature=` و `config_checksum=` در `wan-baseline.last` خالی است؛ علت نبود `cksum` در BusyBox بود و با D-015 رفع شد.
- آپلود Cloudflare در Baseline روی روتر `—` نشان داد، درحالی‌که `curl -T -` دستی (۵ مگابایت) ۲۰۰ برگرداند. علت هنوز نامشخص است. پس از نصب r2 و اجرای دوباره Baseline، این را بخوان و برای تحلیل بفرست: `cat /tmp/pwbench-wan-baseline.diag`
- تب تنظیمات دسته‌بندی شد (D-016). `ui-smoke.js` و ظاهر واقعی روی مرورگر هنوز بررسی نشده‌اند.

## 2.5.3-r3
- علت آپلود `—` رفع شد (کد HTTP ‏100 با خروج ۲۸ پذیرفته می‌شود). پس از نصب باید در Baseline عدد آپلود دیده شود؛ در غیر این صورت `/tmp/pwbench-wan-baseline.diag` را بخوان.

## 2.5.3-r4
- پس از نصب، یک تست کامل بگیر و این‌ها را ببین: «حجم داده تست»، «دفعات/زمان انتظار پذیرش» (باید خیلی کمتر شود) و مدت کل.
- Gemini: در تنظیمات ← «تست نودها» ← سرویس‌های هدف، Gemini را تیک بزن. اگر نتیجه با واقعیت نمی‌خواند: `cat /tmp/pwbench-gemini.diag` (ستون‌ها: نود، دلیل، کد HTTP، URL نهایی) را بفرست تا مارکرها اصلاح شوند.
- هنوز بررسی‌نشده: ظاهر زیرتب‌های تنظیمات و ستون Gemini روی مرورگر واقعی، BusyBox awk، ui-smoke با jsdom.

## 2.5.3-r5
- اجرای واقعی r4 روی روتر خانه (۲۰۲۶-۱۲-۰۲) نشان داد: Baseline، Direct Proof و گیت پذیرش درست کار می‌کنند؛ اما اجرا به‌خاطر ۳۱٪ نود مرده و ۸ انتقال ناموفق `impaired` (۵۰) شد. با D-021 و D-022 همین اجرا اکنون `valid` (۱۰۰) می‌شود.
- آپلود دو نود (`f4w9SHgn`، `JORVdPkM`) بعد از ارسال کل ۲ مگابایت جواب نگرفت. اکنون `-H 'Expect:'` فرستاده می‌شود و در صورت تکرار دلیل `upload_unconfirmed` ثبت می‌شود (D-023). **بررسی‌نشده روی روتر:** آیا `Expect:` خالی همین دو نود را درست می‌کند؟ بعد از نصب یک Full بگیر و `transfer_diag_*` همان نودها را ببین.
- Gemini تأیید شد: دو نود `-1` واقعاً پشتیبانی نمی‌شوند (تست دستی کاربر).
- `router_cpu_avg_pct=unsupported` روی این روتر هنوز باز است.
- `update.sh` (D-024) فقط با mock تست شده. بار اول روی روتر: `sh update.sh --check` و بعد نصب؛ اگر GitHub مستقیم باز نشد از `--proxy` یا `--file` استفاده کن.
