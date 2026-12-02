# سند مرجع پروژه pwbench

## قواعد غیرقابل تغییر بدون تأیید کاربر
- هدف: Benchmark نودهای PassWall2 روی OpenWrt؛ نه ابزار صرفاً VLESS.
- پایداری، سازگاری ARMv7/OpenWrt، Backup/Rollback و تست رگرسیون بر توسعه قابلیت جدید مقدم‌اند.
- هیچ تغییر مستقیمی روی روتر کاربر بدون اجازه صریح انجام نشود.
- PassWall2 localhost proxy فعال نشود؛ تنظیمات و اشتراک‌های PassWall2 بدون اجازه دست‌کاری نشوند.
- فایل نصب tar.gz کامل و قابل انتقال با WinSCP تحویل شود؛ تغییرات نیمه‌کاره به‌عنوان Release نهایی معرفی نشوند.
- Schedule در خانه معمولاً خاموش و اجرای دستی؛ در مغازه فقط ساعات کم‌مصرف. تغییر Schedule بدون تأیید ممنوع.
- Baseline باید زمان‌محور، مستقل از PassWall2 و با Direct Proof محافظه‌کارانه باشد؛ Baseline نامعتبر نباید ظرفیت تخمینی بسازد.
- Override دستی فقط موقت، یک‌بارمصرف، فقط برای Admission و هرگز برای امتیاز نودها یا تاریخچه Baseline.
- wan_target_mbps و dref دائمی منبع ظرفیت یا مرجع امتیازدهی نیستند.
- Providerهای مرورگری مثل Ookla/nPerf/TestSpeed.ir بدون API/CLI مستند، Provider مستقیم محسوب نمی‌شوند.
- تغییرات UI ظاهری غیرضروری تا تثبیت عملکرد به تعویق بیفتند.

## معماری و محیط مرجع
- دو روتر Google WiFi Gale، ipq40xx، ARMv7، OpenWrt 25.12.6، kernel 6.12.112، بسته apk.
- LAN خانه 192.168.1.1/24؛ LAN مغازه 192.168.2.1/24.
- نسخهٔ پایهٔ توسعه ۲.۵.۲؛ نسخهٔ جاری در حال توسعه ۲.۵.۳.
- مسیرهای اصلی: `etc/pwbench/engine.sh`, `wan.sh`, `worker.sh`, `runner.sh`, LuCI controller و view.

## فرآیند جلوگیری از انحراف در نشست‌های بعدی
1. ابتدا همین سند، `ROADMAP_FA.md` و `NEXT_SESSION_FA.md` را بخوان.
2. سپس `CHANGES-*.txt` و تست‌های نسخهٔ جاری را بررسی کن.
3. نسخهٔ قبلی را دست‌نخورده نگه دار؛ فقط روی کپی کاری نسخه جدید کار کن.
4. هیچ تصمیمی را بدون ثبت در `DECISIONS_FA.md` تغییر نده.
5. در پایان هر نشست، وضعیت و مرحلهٔ بعد را در `NEXT_SESSION_FA.md` بنویس.
6. قابلیت تأییدشده را حذف یا ساده‌سازی نکن؛ اگر محدودیت ابزار مانع شد، دقیقاً گزارش بده و ادامه را به نشست بعد منتقل کن.

## وضعیت ۲.۵.۳
- پیاده‌سازی اصلی و اصلاحات Direct Proof/Admission در کپی کاری انجام شده‌اند؛ Full regression شامل ۸۰ تست اصلی (۸۴ با LUA/LUAC)، ۶۶ تست WAN و ۴ تست runner موفق است.
- WAN suite با awk سیستم ۶۶ تست موفق دارد (BusyBox awk پس از آخرین اصلاح اجرا نشده)؛ Lua routes/settings و بررسی bytecode نیز جداگانه موفق بوده‌اند.
- تست Provider واقعی و روتر واقعی هنوز انجام نشده است؛ بستهٔ جدید ساخته یا نصب نشده و نسخه Release نیست.

## Direct Proof — استثنای محدود PassWall2
- Rule عادی و دقیق PassWall2 با `fwmark 0x50535732 lookup 999` فقط وقتی قابل قبول است که جدول ۹۹۹ دقیقاً یک route از نوع `local default dev lo table 999 scope host` داشته باشد و هیچ route دیگری در آن جدول نباشد.
- هر Rule دیگر، استفادهٔ مجدد از priority، یا route اضافی/متفاوت در جدول ۹۹۹، Direct Proof را unverified می‌کند.
- بررسی nftables از تمام chainهای دارای `hook output` آغاز می‌شود و `jump`/`goto`ها را به‌صورت بازگشتی دنبال می‌کند. dispatch عادی fw4 فقط وقتی پذیرفته است که مقصدها و زنجیره‌های تو در تو هیچ mark/oif/iif rewrite، NAT، TPROXY، redirect، queue یا diversion مشابه نداشته باشند. مقصد ناشناخته fail-closed است.
- JSON وضعیت WAN از ubus به‌صورت whitespace-insensitive خوانده می‌شود.

## رفتار ظرفیت جهت‌دار
- شرط وجود ظرفیت فقط برای جهت واقعی انتقال همان Run بررسی می‌شود؛ Upload صفر، ظرفیت Upload را اجباری نمی‌کند.
- جهت `wan_direction` فقط جهت‌های انتخاب‌شده و دارای workload را وارد الزام Admission می‌کند.
- خاموش‌کردن WAN-aware با CLI باید پس از خواندن config اعمال شود؛ WAN-aware روشن همچنان Baseline را اجباری می‌کند.


## تکمیل بررسی Firewall برای Direct Proof
- در nftables، بررسی output-hook علاوه بر `oif/iif`، نوشتن `oifname/iifname` را نیز رد می‌کند.
- در iptables-save، تمام زنجیره‌های `OUTPUT` در جدول‌های موجود و jump/gotoهای قابل‌دسترسی بازگشتی بررسی می‌شوند؛ targetهای mark/connmark، NAT، TPROXY، ROUTE، SET، FLOWOFFLOAD، queue و diversion رد می‌شوند.
- مقصد ناشناخته و named verdict map حل‌نشده در زنجیرهٔ OUTPUT fail-closed هستند؛ زنجیره‌های امن متصل به OUTPUT که به targetهای معمول و بی‌خطر ختم شوند مجازند.
- زنجیره‌های helper غیرقابل‌دسترسی از output-hook، از جمله helperهای PassWall2 که فقط از مسیر prerouting استفاده می‌شوند، به‌تنهایی دلیل رد Direct Proof نیستند. fixture تستی برای سنجش reachability شامل یک action ناامن مصنوعی در helper بدون caller است؛ این action به‌عنوان محتوای واقعی ruleset کاربر تلقی نمی‌شود.


## آخرین وضعیت تست در کپی کاری
- Full suite: ۸۰ تست اصلی موفق؛ WAN suite: ۶۶ تست موفق با awk سیستم (BusyBox پس از آخرین اصلاح اجرا نشده)؛ standalone runner: ۴ تست موفق.
- `texluac -p` و بررسی bytecode برای ۱۲۰ local function موفق؛ Lua routes (۴۷ check) و settings transaction نیز با texlua موفق.
- UI smoke به‌علت نبود jsdom و Provider/روتر واقعی هنوز اجرا نشده‌اند.
