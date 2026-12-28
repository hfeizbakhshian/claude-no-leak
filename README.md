# claude-no-leak

اجرای Claude Code روی لینوکس، مک و ویندوز، طوری که **ترافیک اینترنت از پروکسی عبور کند**. لانچر لینوکس اتصال مستقیم به زیرشبکهٔ خصوصی محل اتصال را هم مجاز می‌کند.

هر سناریو یک «کلید قطع» (kill switch) دارد که مسیر مستقیم به اینترنت را می‌بندد. اگر پروکسی خاموش باشد، یا IP خروجی‌اش در کشور مورد انتظار (پیش‌فرض آلمان، `DE`) نباشد، Claude اجرا نمی‌شود. وسط کار هم هر ۲ دقیقه کشور خروجی دوباره بررسی می‌شود و اگر عوض شده باشد، تونل قطع می‌شود.

| سیستم‌عامل | پوشه | کلید قطع | دسترسی لازم |
|---|---|---|---|
| لینوکس | `linux-native/` | فیلتر IP خودِ systemd با دسترسی به loopback و زیرشبکهٔ خصوصی شناسایی‌شده | یک بار `sudo` موقع نصب با کاربر عادی |
| مک | `mac-native/` | پروفایل Seatbelt با `sandbox-exec` | بدون نیاز به ادمین |
| ویندوز | `windows-native/` | قانون خروجی Windows Firewall برای فایل اجرایی Claude | PowerShell با دسترسی Administrator |
| داکر (قدیمی) | `docker/` | iptables داخل کانتینر | داکر |

---

## ۱. راه‌اندازی پروکسی (v2ray)

همه‌ی اسکریپت‌ها فرض می‌کنند یک پروکسی روی **`127.0.0.1:10808`** در حال اجراست. ساده‌ترین راه، یک کلاینت v2ray/Xray است که روی همین پورت گوش بدهد.

### کلاینت پیشنهادی

- **ویندوز:** [v2rayN](https://github.com/2dust/v2rayN/releases)
- **مک:** v2rayN (نسخه‌ی macOS از همان صفحه‌ی releases)، یا هر کلاینتی که پورت محلی SOCKS بدهد (V2Box، FoXray و …)
- **لینوکس:** v2rayN (نسخه‌ی لینوکس)، [v2rayA](https://github.com/v2rayA/v2rayA)، یا خودِ Xray-core با فایل کانفیگ (پایین‌تر)

### تنظیمات کلاینت

1. **کانفیگ سرور** (لینک `vless://` ، `vmess://` ، `trojan://` و …) را وارد کنید: در v2rayN از منوی *Servers → Import from clipboard*.
2. **سرور آلمان انتخاب کنید.** اسکریپت‌ها فقط با IP خروجی آلمان اجرا می‌شوند (برای کشور دیگر بخش «تنظیمات» را ببینید).
3. **پورت محلی را `10808` بگذارید.** در v2rayN: *Settings → Parameter settings → Local port (socks)*. پیش‌فرض v2rayN همین `10808` است و هم SOCKS5 و هم HTTP را روی آن جواب می‌دهد، که برای همه‌ی سناریوها لازم است.
4. **Routing را روی Global (همه از پروکسی) بگذارید.** حالت‌هایی مثل «Bypass Iran» برای Claude مشکلی ایجاد نمی‌کنند، ولی Global مطمئن‌تر است.
5. **«Allow connections from LAN» را خاموش نگه دارید**، مگر برای سناریوی داکر (پایین‌تر).
6. System proxy و TUN لازم نیستند؛ اسکریپت‌ها خودشان Claude را به پروکسی وصل می‌کنند.

### تست پروکسی

قبل از هر چیز، مطمئن شوید پروکسی کار می‌کند و خروجی‌اش آلمان است. اگر IPinfo پاسخ نداد، همان آدرس را در دستور با `https://ipwho.is/?fields=success,country_code` جایگزین کنید:

```bash
# لینوکس و مک
curl --socks5-hostname 127.0.0.1:10808 https://ipinfo.io/country
```

```powershell
# ویندوز
curl.exe -x http://127.0.0.1:10808 https://ipinfo.io/country
```

برای خروجی آلمان، IPinfo مقدار `DE` و IPWHOIS فیلد `country_code` با مقدار `DE` را برمی‌گرداند. لانچرها در صورت خطا یا پاسخ نامعتبر، سرویس HTTPS بعدی را امتحان می‌کنند. با تنظیم `CLAUDE_IP_API_KEY`، سرویس IP-API Pro هم در دسترس است.

### Xray-core بدون کلاینت گرافیکی (لینوکس / مک)

اگر Xray را مستقیم اجرا می‌کنید، بخش `inbounds` کانفیگ باید این‌طور باشد (بخش `outbounds` همان کانفیگ سرور شماست):

```json
{
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": { "udp": true }
    }
  ]
}
```

```bash
xray run -c config.json
```

`listen` حتماً `127.0.0.1` باشد، نه `0.0.0.0`.

---

## ۲. نصب

اول مخزن را بگیرید:

```bash
git clone https://github.com/hfeizbakhshian/claude-no-leak.git
cd claude-no-leak
```

اسکریپت نصب، اگر Claude نصب نباشد، نسخه‌ی رسمی را **از طریق همان پروکسی** دانلود و نصب می‌کند؛ پس قبل از اجرا v2ray باید روشن باشد. اجرای دوباره‌ی اسکریپت بی‌خطر است: لاگین و تاریخچه‌ی Claude را پاک نمی‌کند.

اسکریپت یک فایل `~/.claude/CLAUDE.md` (دستورالعمل‌های Claude برای همان سیستم‌عامل) هم نصب می‌کند و نسخه‌ی قبلی را با پسوند `.backup` نگه می‌دارد.

### لینوکس

پیش‌نیازها `systemd`، `python3` و `curl` هستند. تشخیص زیرشبکه به فرمان `ip` از بستهٔ `iproute2` نیاز دارد. برای نصب با کاربر عادی، `sudo` هم لازم است.

```bash
bash linux-native/claude_native_setup.sh
```

با کاربر عادی، نصب یک بار رمز `sudo` را برای تنظیم `/usr/local/bin/claude-jail` و قانون sudoers مخصوص آن می‌پرسد. از شل `root`، همین فرمان را اجرا کنید. نصب در خانهٔ روت انجام می‌شود و اجرای `claude` با دسترسی روت داخل محدودهٔ شبکهٔ systemd انجام می‌شود.

در هر اجرا، لانچر زیرشبکهٔ خصوصی IPv4 را از آدرس انتخاب‌شدهٔ اینترفیس خروجی پیدا می‌کند و پیشوند را در ترمینال نشان می‌دهد. اگر زیرشبکهٔ خصوصی پیدا نشود، دسترسی مستقیم به LAN غیرفعال می‌ماند. برای کلاینت‌هایی که CIDR را در `NO_PROXY` پشتیبانی نمی‌کنند، آدرس مقصد محلی را در تنظیمات همان کلاینت از پروکسی مستثنا کنید، مثلاً `curl --noproxy 192.168.70.10 http://192.168.70.10/`.

### مک

پیش‌نیازها: `python3` و `curl`. اگر `python3` نصب نیست:

```bash
xcode-select --install
```

بعد:

```bash
bash mac-native/claude_native_setup.sh
```

دسترسی ادمین لازم نیست.

> **توجه:** قابلیت `/sandbox` خودِ Claude Code هم از `sandbox-exec` استفاده می‌کند و مک معمولاً اجازه‌ی یک sandbox داخل sandbox دیگر را نمی‌دهد، پس آن قابلیت ممکن است داخل این محیط کار نکند.

### لینوکس و مک: PATH

wrapper در `~/.local/bin/claude` نصب می‌شود. اگر این پوشه در PATH نیست، اضافه‌اش کنید (`~/.zshrc` در مک، `~/.bashrc` در لینوکس):

```bash
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

و یک ترمینال جدید باز کنید.

### ویندوز

PowerShell را **Run as Administrator** باز کنید (ساختن قانون فایروال دسترسی ادمین می‌خواهد):

```powershell
cd claude-no-leak
powershell -ExecutionPolicy Bypass -File .\windows-native\claude_native_setup.ps1
```

اسکریپت پوشه‌ی `%USERPROFILE%\.claude-proxy-wrapper` را به ابتدای PATH اضافه می‌کند. **یک ترمینال جدید باز کنید** تا اعمال شود.

> در ویندوز، پروکسی از نوع HTTP استفاده می‌شود. پورت `10808` در v2rayN هر دو نوع را جواب می‌دهد؛ اگر کلاینت شما HTTP را روی پورت دیگری (مثلاً `10809`) می‌دهد، قبل از اجرا `$env:CLAUDE_PROXY_PORT = 10809` را بزنید.

### داکر (قدیمی)

پیش‌نیازها: داکر، و پروکسی‌ای که از داخل کانتینر در دسترس باشد. برای همین در این حالت باید **«Allow connections from LAN»** در v2rayN روشن باشد (یا در Xray: `"listen": "0.0.0.0"`)، و پورت `10808` هم SOCKS و هم HTTP را جواب بدهد.

```bash
bash docker/claude_startup.sh
```

اجرای دوبارهٔ این دستور از مخزن، اسکریپت ورود جدید را برای wrapper نصب می‌کند تا بررسی کشور روی همان ایمیج Docker به‌روز شود.

---

## ۳. اجرا

در هر سه سیستم‌عامل فقط کافی است بزنید:

```bash
claude
```

wrapper قبل از اجرای Claude این‌ها را چک می‌کند و اگر هر کدام رد شود، Claude را اجرا نمی‌کند:

1. پروکسی روی `127.0.0.1:10808` روشن است.
2. IP خروجی پروکسی در کشور مورد انتظار است.
3. `api.anthropic.com` از طریق پروکسی در دسترس است.
4. کلید قطع واقعاً فعال است (در لینوکس و مک با یک تست واقعی شبکه از داخل محیط بسته).

---

## ۴. تنظیمات

همه با متغیر محیطی، قبل از اجرای `claude` (یا اسکریپت نصب):

| متغیر | پیش‌فرض | کاربرد |
|---|---|---|
| `CLAUDE_EXPECTED_COUNTRY` | `DE` | کد دوحرفی کشوری که IP خروجی باید در آن باشد |
| `CLAUDE_TIMEZONE` | `Europe/Berlin` | منطقه‌ی زمانی Claude؛ با کشور خروجی هماهنگش کنید |
| `CLAUDE_COUNTRY_RECHECK_SECONDS` | `120` | فاصله‌ی بررسی دوباره‌ی کشور حین کار |
| `CLAUDE_SOCKS_PORT` | `10808` | پورت SOCKS5 (لینوکس و مک) |
| `CLAUDE_PROXY_PORT` | `10808` | پورت پروکسی HTTP (ویندوز) |
| `CLAUDE_RELEASE_CHANNEL` | `latest` | کانال نسخه‌ی Claude موقع نصب (`latest` یا `stable`؛ لینوکس و مک) |
| `CLAUDE_REAL_BINARY` | — | مسیر دستی فایل اجرایی Claude، اگر پیدا نشد (لینوکس و مک) |

مثال، برای سرور هلند:

```bash
export CLAUDE_EXPECTED_COUNTRY=NL
export CLAUDE_TIMEZONE=Europe/Amsterdam
claude
```

```powershell
$env:CLAUDE_EXPECTED_COUNTRY = 'NL'
$env:CLAUDE_TIMEZONE = 'Europe/Amsterdam'
claude
```

پروکسی فقط روی `127.0.0.1` پذیرفته می‌شود؛ آدرس دیگری بدهید، wrapper اجرا نمی‌شود.

---

## ۵. رفع اشکال

| پیغام | علت و راه‌حل |
|---|---|
| `proxy is not listening on 127.0.0.1:10808` | v2ray خاموش است یا روی پورت دیگری است. روشنش کنید، یا پورت را با متغیرهای بالا عوض کنید. |
| `the proxy exit IP is in 'XX', expected 'DE'` | سرور انتخاب‌شده آلمان نیست. سرور را عوض کنید، یا `CLAUDE_EXPECTED_COUNTRY` را تنظیم کنید. |
| `... is in 'unknown'` | پروکسی وصل نیست یا سرور جواب نمی‌دهد. تست `curl` بخش ۱ را بزنید. |
| خطای HTTP 403 موقع نصب | IP این سرور توسط `downloads.claude.ai` بلاک شده. سرور دیگری انتخاب کنید و اسکریپت را دوباره اجرا کنید. |
| `Anthropic is unreachable through the ... proxy` | پروکسی وصل است ولی به Anthropic نمی‌رسد. سرور را عوض کنید. |
| `the proxy exit IP moved to 'XX'. Cutting the tunnel.` | وسط کار IP خروجی عوض شد و تونل عمداً قطع شد. سرور را درست کنید و `claude` را دوباره اجرا کنید. |
| `the network jail is not being enforced` / `could not be set up` | کلید قطع فعال نشد و Claude برای جلوگیری از نشت اجرا نشد. اسکریپت نصب همان سیستم‌عامل را دوباره اجرا کنید. |
| ویندوز: `kill-switch firewall rule is missing` | اسکریپت نصب را دوباره با PowerShell ادمین اجرا کنید (مثلاً بعد از آپدیت Claude که مسیر فایلش عوض شده). |
| `claude: command not found` | PATH تنظیم نشده؛ بخش PATH یا باز کردن ترمینال جدید. |

بعد از آپدیت Claude یا هر مشکلی، اجرای دوباره‌ی اسکریپت نصب بی‌خطر است.

## Claude Desktop روی لینوکس

نسخهٔ رسمی بتا برای Ubuntu 22.04 به بالا و Debian 12 به بالا (amd64 و arm64) عرضه شده است. لانچر به `systemd`، `sudo`، `dbus-daemon`، `python3` و `curl` نیاز دارد. دانلود بسته به `gpg` و `gpgv` هم نیاز دارد. [راهنمای رسمی Anthropic](https://code.claude.com/docs/en/desktop-linux)

اگر بسته از قبل نصب شده، مستقیم سراغ آزمون و اجرا بروید. برای دانلود از SOCKS5 محلی و تأیید امضای مخزن و SHA-256 بسته:

```bash
bash 'claude desktop/launch.sh' --download "$HOME/Downloads/claude-desktop.deb"
```

برای اینکه به‌روزرسانی خودکار Anthropic از مسیر عادی سیستم انجام نشود، پیش از نصب مقدار `CLAUDE_DESKTOP_ADD_REPO="false"` را طبق راهنمای رسمی در `/etc/default/claude-desktop` تنظیم کنید. اگر قبلاً مخزن Anthropic را ثبت کرده‌اید، تنظیمات آن را جداگانه بررسی کنید. سپس بستهٔ محلی را نصب کنید:

```bash
sudo apt install --no-install-recommends "$HOME/Downloads/claude-desktop.deb"
```

برای آزمون مسیر شبکه بدون باز شدن برنامه و سپس اجرای محافظت‌شده:

```bash
bash 'claude desktop/launch.sh' --check
bash 'claude desktop/launch.sh'
```

لانچر، Claude و پردازه‌های فرزندش را در یک namespace شبکه با فقط رابط loopback اجرا می‌کند. مسیر HTTPS از یک سوکت Unix به SOCKS5 روی `127.0.0.1:10808` می‌رسد و DNS مقصد در پروکسی حل می‌شود. اگر بررسی دوره‌ای کشور خروجی خطا بدهد یا کشور عوض شود، لانچر پل و سرویس را می‌بندد. تنظیمات `CLAUDE_SOCKS_PORT`، `CLAUDE_EXPECTED_COUNTRY`، `CLAUDE_TIMEZONE` و `CLAUDE_COUNTRY_RECHECK_SECONDS` همان پیش‌فرض‌های بخش قبل را دارند.

برای ورود از طریق مرورگر، لانچر Google Chrome نصب‌شده در `/usr/bin/google-chrome-stable` را با پروفایل جدا در همان محیط ایزوله باز می‌کند. برای مرورگر Chromium-based نصب‌شده در مسیر دیگر، `CLAUDE_DESKTOP_BROWSER` را روی مسیر کامل آن بگذارید. کلیددان و portalهای دسکتاپ میزبان از این محیط در دسترس نیستند، بنابراین ممکن است لازم باشد دوباره وارد حساب شوید. پوشهٔ پروفایل پیش‌فرض `~/.local/state/claude-desktop-proxy` است.

برای اجرای محافظت‌شده از همین لانچر استفاده کنید. میانبر پیش‌فرض سیستم و مرورگر عادی در محیط شبکهٔ خودشان اجرا می‌شوند. این روش IP مستقیم اتصال برنامه را محافظت می‌کند. سرویس همچنان IP خروجی پروکسی و اطلاعاتی را که در حساب یا گفتگو می‌فرستید دریافت می‌کند.

برای دیدن خروجی کامل Electron در ترمینال، اجرا را با `CLAUDE_DESKTOP_RAW_LOGS=1` شروع کنید.

## Claude Desktop روی ویندوز

پراکسی HTTP روی `127.0.0.1:10808` را روشن کنید. در همان حسابی که قرار است Claude را اجرا کند، **Windows PowerShell** را با **Run as administrator** باز کنید و از ریشهٔ مخزن اجرا کنید:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\claude desktop\setup-windows.ps1"
```

اسکریپت بستهٔ رسمی MSIX را برای x64 یا ARM64 از پراکسی دانلود می‌کند و Windows امضای بسته را هنگام نصب بررسی می‌کند. سپس برای فایل‌های اجرایی همان نسخه در Windows Defender Firewall قانون خروجی می‌گذارد و میانبر **Claude (Protected)** را روی Desktop و در Start می‌سازد. برنامه را با همین میانبر باز کنید تا تنظیم پراکسی، بررسی گارد و پایش کشور خروجی اعمال شود. [راهنمای نصب رسمی Windows](https://support.claude.com/en/articles/12622703-deploy-claude-desktop-for-windows)

میانبر برنامه را با شناسهٔ MSIX در نشست عادی ویندوز باز می‌کند. اگر خواندن قوانین فایروال به مجوز مدیر نیاز داشته باشد، UAC فقط برای بررسی قوانین باز می‌شود. برای به‌روزرسانی میانبر قدیمی، دستور نصب را دوباره اجرا کنید.

اگر میانبر پنجره‌ای باز نکرد، گزارش اجرا و رویدادهای مرتبط ویندوز را با `Get-Content "$env:LOCALAPPDATA\Claude Desktop Proxy\launch.log" -Tail 60` در PowerShell بخوانید.

نصب، پراکسی را با گزینهٔ رسمی `egressProxyUrl` در سیاست حساب ویندوز برای Claude Desktop ثبت می‌کند. اگر سیاست سراسری سازمان روی دستگاه وجود داشته باشد، اولویت با آن است. [راهنمای تنظیم پراکسی Claude Desktop](https://claude.com/docs/third-party/claude-desktop/network-proxy)

پیش‌فرض کشور خروجی `DE` و فاصلهٔ پایش ۱۲۰ ثانیه است. پیش از نصب می‌توانید `CLAUDE_PROXY_PORT`، `CLAUDE_EXPECTED_COUNTRY` و `CLAUDE_COUNTRY_RECHECK_SECONDS` را تنظیم کنید. اگر پراکسی قطع شود یا کشور خروجی دیگر تأیید نشود، لانچر برنامه را می‌بندد.

برای دیدن نتیجهٔ تشخیص کشور و پاسخ HTTPS از `claude.ai`، بدون نصب یا اجرای Claude، فرمان را با `-Mode CheckProxy -Verbose` اجرا کنید. اگر کلید IP-API Pro دارید، متغیر `CLAUDE_IP_API_KEY` را تنظیم کنید تا این سرویس هم به فهرست پشتیبان HTTPS اضافه شود. نسخهٔ رایگان IP-API فقط HTTP دارد. [مستندات IP-API](https://www.ip-api.com/docs/api%3Ajson)

برای دانلود به‌روزرسانی و تنظیم گارد نسخهٔ جدید، Claude را کامل ببندید و فرمان نصب را با `-Update` اجرا کنید. اگر برنامه از مسیر دیگری به‌روزرسانی شد، اجرای دوبارهٔ فرمان نصب گارد را برای نسخهٔ نصب‌شده تنظیم می‌کند. حالت `-Mode Check` پراکسی و قوانین فعال را بدون باز کردن Claude بررسی می‌کند.

گارد ویندوز روی فایل‌های اجرایی بسته اعمال می‌شود. برای ورود در مرورگر خارجی، پراکسی همان مرورگر را هم تنظیم کنید. درخواست‌های DNS واگذارشده به سرویس مشترک ویندوز و ابزارهای بیرون از بسته، پوشش این قوانین را ندارند.
