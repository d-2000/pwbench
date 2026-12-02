# نقشه راه pwbench

## اولویت P0 — تثبیت ۲.۵.۳
- [x] تب مستقل Baseline و endpointهای وضعیت/شروع (پیاده‌سازی اولیه)
- [x] ذخیره نتیجه و cache زمان‌دار با signature
- [x] Direct Proof مجدد هنگام استفاده از cache
- [x] جداسازی Override/target از امتیاز نود
- [x] Scheduler پیش از اجرای زمان‌بندی‌شده Baseline مستقیم می‌گیرد و در نبود ظرفیت لازم با علت مشخص Skip می‌کند
- [x] تست mock برای cache reuse/expiry، تغییر Provider و رد cache در صورت تغییر policy route
- [x] استثنای محدود PassWall2 fwmark/table 999 و پیمایش بازگشتی nftables output-chain با تست BusyBox awk
- [x] پیمایش بازگشتی iptables-save OUTPUT chain، رد مقصد ناشناخته و پوشش نوشتن oifname/iifname، named verdict map و FLOWOFFLOAD؛ fixture چیدمان مشاهده‌شدهٔ fw4/PassWall2 اضافه شد
- [x] خروجی خالی/بدون OUTPUT در `iptables-save` دیگر Direct Proof را رد نمی‌کند (D-014)
- [x] الزام ظرفیت فقط برای جهت‌های دارای workload و اعمال درست CLI overrideهای WAN-aware/Baseline
- [x] تشخیص JSON فشرده/فاصله‌دار ubus و اصلاح fixtureهای Direct Baseline
- [x] تست standalone runner برای گزارش موفق/ناموفق و قفل مشترک
- [ ] تست نهایی Override یک‌بارمصرف از مسیر کامل UI تا Engine
- [x] تست mock نصب تازه، rollback، uninstall و permissionها در Full suite
- [ ] ارتقای واقعی از نصب ۲.۵.۲ روی روتر و بررسی LuCI/permissionها در OpenWrt
- [ ] تست UI smoke با jsdom (در محیط فعلی نصب نیست) و Lua واقعی 5.1/LuCI روی OpenWrt
- [ ] تست روی روتر خانه با Schedule خاموش؛ سپس تأیید کاربر برای مغازه

## P1 — بعد از تثبیت
- [ ] بررسی و رفع ایرادهای گزارش اجرای 2026-11-30 (به‌ویژه transfer invalids/start failures)
- [ ] بررسی داده‌های speed/low_confidence/node و روش validity scoring
- [ ] تکمیل نمایش تاریخچه کامل Baseline و مقایسه روندها
- [ ] تکمیل manual subscription update workflow فقط در صورت بازگشت به این محدوده و تأیید کاربر

## خارج از محدودهٔ ۲.۵.۳
- بازطراحی ظاهری داشبورد
- افزودن Providerهای فاقد API/CLI مستند
- تغییر تنظیمات یا اشتراک‌های PassWall2
