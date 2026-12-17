//+------------------------------------------------------------------+
//|                              EA_Gold_Combo_TBO_ARB_v2.mq5        |
//|                                                                  |
//|  GABUNGAN 2 STRATEGI DALAM 1 EA (XAUUSDc), modul independen:     |
//|   [TBO] Trend Breakout H1  = EA_TrendBreakout_H1_v2_1_Safe       |
//|   [ARB] Asian Range Breakout = EA_Asian_Range_Breakout_v2        |
//|                                                                  |
//|  Logika entry/exit tiap modul sama seperti aslinya.              |
//|                                                                  |
//|  PERUBAHAN v2 (dari combo v1):                                   |
//|   1) PROTEKSI PER MODUL (InpGuardPerModule = true):              |
//|      - TBO monthly stop dihitung dari P/L MODUL TBO sendiri      |
//|      - ARB batas harian/bulanan dihitung dari P/L MODUL ARB      |
//|      - ARB kill switch dari kurva equity MODUL ARB sendiri       |
//|      Rugi satu modul tidak lagi mematikan modul lain.            |
//|      (false = perilaku v1: pakai equity seluruh akun)            |
//|   2) ARB default memakai trailing R-MULTI (kelipatan R),         |
//|      TP dimatikan, kill switch default 25%.                      |
//|                                                                  |
//|  Catatan: semua input diberi awalan InpTBO_ / InpARB_            |
//|  Modul dipisah via Magic Number (TBO 99215, ARB 99102)           |
//|  SYARAT: akun HEDGING (posisi TBO & ARB tidak boleh netting)     |
//+------------------------------------------------------------------+
#property copyright   "Combo TBO + ARB"
#property tester_file  "news_export.csv"   // disalin otomatis ke tester dari MQL5\Files
#property version     "3.90"
#property description "v3.9 = v3.8 + modul Donchian H1 96 v3 (DNV3): batas lot minimum, anti-kejar harga, kalender live, cash adjust, kontrol duplikasi ARB-ASB"
//+------------------------------------------------------------------+
//| v3.9 = v3.8 + MODUL DONCHIAN (DNV3), dipindah dari v3.6:         |
//|  - Donchian H1 96 v3 = modul ke-6, magic 770055. Logika entry/   |
//|    exit identik EA_Gold_H1_Donchian96_v3 (sudah dicocokkan).     |
//|  - Semua proteksi akun Combo memakai CMB_Equity() (equity TANPA  |
//|    P/L Donchian), jadi modul lama berperilaku seperti sebelum    |
//|    Donchian ditambahkan. Sizing lot modul lama tetap dari saldo  |
//|    akun total (sama seperti v3.6).                               |
//|  - Donchian punya proteksi sendiri: DDT, rugi bulanan, kill.     |
//|  - Tambahan v3.9: filter berita opsional untuk Donchian          |
//|    (InpDNV3_UseNewsFilter, default OFF = sama seperti hasil      |
//|    backtest Donchian yang sudah ada), cek hedging bila ada modul |
//|    lain aktif, dan cash adjust ikut menskalakan acuan Donchian.  |
//|  - Belum dicompile dari sini. Jika ada error, kirim pesannya.    |
//+------------------------------------------------------------------+
//| v3.4 (tambahan modul ASB):                                       |
//|  ASB = Asian Session Breakout tranche KEDUA dari range Asia,     |
//|  entry sampai jam 15, maks 2 entry/hari, SL = lebar range,       |
//|  TP FIX 2R (tanpa trailing), risk default 1%/trade, magic 99301. |
//|  Tujuan: mengisi bulan-bulan tipis (Feb/Mei/Jul/Okt) dengan      |
//|  income kecil yang konsisten, tanpa mengubah modul lama.         |
//|  Hasil uji data M5 Jan-Okt 2026: +33,6R, profit 9/10 bulan.      |
//+------------------------------------------------------------------+
//| v3.5 DDT PER MODUL:                                              |
//|  - DD throttle dihitung dari PnL MODUL sendiri (realized +       |
//|    floating), diskalakan ke puncak equity akun.                  |
//|  - Tujuannya: DD ASB tidak lagi memotong lot ARB/GMP/TBO.        |
//|  - ASB dapat dikecualikan total dari DDT (default ON).           |
//|  - Mode global v3.4 tetap tersedia (InpDDT_PerModule = false).    |
//|  - Guard baru: equity akun turun >= 20% dari puncak -> tutup     |
//|    semua posisi EA + blok entry baru (bisa diubah/dimatikan).    |
//+------------------------------------------------------------------+
//| v3.51 ASB 2 SLOT:                                                |
//|  - ASB boleh punya maksimal 2 posisi terbuka bersamaan.          |
//|  - Slot kedua hanya terbuka pada BREAKOUT BARU: harga harus      |
//|    kembali masuk range Asia dulu (re-arm), lalu menembus lagi.    |
//|  - Tetap dibatasi InpASB_MaxTradesPerDay (default 2/hari).       |
//+------------------------------------------------------------------+

#include <Trade\Trade.mqh>
#include <Trade\SymbolInfo.mqh>

CTrade      tboTrade;
CTrade      arbTrade;
CSymbolInfo tboSymb;

// [DNV3] prototipe (definisi di blok DNV3 sebelum OnInit)
double CMB_Equity();                       // equity akun TANPA P/L Donchian
double CMB_Balance();                      // saldo akun TANPA P/L Donchian
bool   DNV3_CountsInCAP(const long mg);    // posisi Donchian dihitung di CAP?

//+------------------------------------------------------------------+
//| [DDT] DRAWDOWN THROTTLE (v3.5: per modul)                        |
//|  Saat equity MODUL turun >= Thr1% dari puncak modul, lot entry   |
//|  BARU modul itu dikalikan Factor1; >= Thr2% dikalikan Factor2.   |
//|  DD ASB tidak lagi memotong lot ARB/GMP/TBO.                     |
//|  Mode global v3.4 tetap tersedia (InpDDT_PerModule = false).     |
//|  Posisi yang sudah terbuka tidak diubah.                         |
//+------------------------------------------------------------------+
input group "=== [DDT] DRAWDOWN THROTTLE ==="
input bool   InpDDT_Enable      = true;    // Aktifkan throttle drawdown
input int    InpDDT_Basis       = 1;       // [mode global] 0 = saldo, 1 = equity
input double InpDDT_Thr1Pct     = 4.0;     // DD dari puncak >= x% -> lot x Factor1
input double InpDDT_Factor1     = 0.5;     // Pengali lot tahap 1
input double InpDDT_Thr2Pct     = 10.0;    // DD dari puncak >= x% -> lot x Factor2 (0 = nonaktif)
input double InpDDT_Factor2     = 0.25;    // Pengali lot tahap 2
input bool   InpDDT_ResetPeak   = false;   // true sekali: reset puncak global (setelah deposit/withdraw)

input group "=== [DDT] MODE PER MODUL (v3.5) ==="
input bool   InpDDT_PerModule   = false;    // true = DDT per modul; false = global (v3.4)
input bool   InpDDT_ExcludeASB  = false;    // true = lot ASB tidak pernah dipotong DDT

enum ENUM_DDT_MODULE
{
   DDT_MOD_TBO = 0,
   DDT_MOD_ARB = 1,
   DDT_MOD_ASB = 2,
   DDT_MOD_GMP = 3
};

double   g_ddt_peak       = 0.0;
double   g_ddt_lastF      = 1.0;
string   g_ddt_gv         = "";
double   g_ddt_modPeakPnl[4];
double   g_ddt_modLastF[4];

// guard drawdown akun 20% (v3.5)
input group "=== [GUARD] HARD EQUITY DRAWDOWN (v3.5) ==="
input bool   InpDDGuard_Enable    = true;   // Aktifkan guard DD akun
input double InpDDGuard_MaxPct    = 20.0;   // Equity turun >= x% dari puncak -> stop
input bool   InpDDGuard_CloseAll  = true;   // Tutup semua posisi EA saat guard aktif
input bool   InpDDGuard_Reset     = false;  // true sekali: reset latch guard (live)

double g_ddg_peak = 0.0;
bool   g_ddg_hit  = false;
string g_ddg_gv   = "";
datetime g_ddg_lastCloseTry = 0;
CTrade   g_ddg_trade;

double DDT_FactorFor(const int moduleId);   // definisi setelah input GMP
void   DDT_ModuleInit();                    // definisi setelah input GMP

double DDT_Value()
{
   return (InpDDT_Basis == 1) ? CMB_Equity() : CMB_Balance();
}

void DDT_Init()
{
   g_ddt_gv = StringFormat("DDT_%I64d_", AccountInfoInteger(ACCOUNT_LOGIN));
   double v = DDT_Value();
   bool tester = (MQLInfoInteger(MQL_TESTER) != 0);

   // Di strategy tester jangan pakai GV lama: mulai bersih dari nilai awal.
   if(tester)
   {
      g_ddt_peak = v;
   }
   else
   {
      if(InpDDT_ResetPeak) GlobalVariableSet(g_ddt_gv + "peak", v);
      g_ddt_peak = GlobalVariableCheck(g_ddt_gv + "peak") ? GlobalVariableGet(g_ddt_gv + "peak") : v;
      if(v > g_ddt_peak) g_ddt_peak = v;
      GlobalVariableSet(g_ddt_gv + "peak", g_ddt_peak);
   }

   g_ddt_lastF = 1.0;
   if(InpDDT_Enable)
      PrintFormat("DDT aktif | dasar=%s | puncak=%.2f | Thr1=%.1f%%->x%.2f | Thr2=%.1f%%->x%.2f",
                  (InpDDT_Basis == 1 ? "equity" : "saldo"), g_ddt_peak, InpDDT_Thr1Pct, InpDDT_Factor1, InpDDT_Thr2Pct, InpDDT_Factor2);
}

// pengali lot untuk entry baru
double DDT_Factor()
{
   if(!InpDDT_Enable) return 1.0;
   double v = DDT_Value();
   if(v > g_ddt_peak)
   {
      g_ddt_peak = v;
      if(MQLInfoInteger(MQL_TESTER) == 0) GlobalVariableSet(g_ddt_gv + "peak", g_ddt_peak);
   }
   double dd = (g_ddt_peak > 0.0) ? (g_ddt_peak - v) / g_ddt_peak * 100.0 : 0.0;
   double f = 1.0;
   if(InpDDT_Thr1Pct > 0.0 && dd >= InpDDT_Thr1Pct) f = InpDDT_Factor1;
   if(InpDDT_Thr2Pct > 0.0 && dd >= InpDDT_Thr2Pct) f = InpDDT_Factor2;
   if(f != g_ddt_lastF)
   {
      PrintFormat("DDT: DD %.1f%% dari puncak (%.2f) -> pengali lot %.2f", dd, g_ddt_peak, f);
      g_ddt_lastF = f;
   }
   return f;
}

//+------------------------------------------------------------------+
//| [CAP] BATAS POSISI SEARAH LINTAS MODUL (TBO + ARB + GMP)         |
//|  Menolak entry baru jika jumlah posisi EA ini yang searah sudah  |
//|  >= MaxSameDir. Memutus penumpukan posisi korelasi tinggi.       |
//+------------------------------------------------------------------+
input group "=== [CAP] BATAS POSISI SEARAH (semua modul) ==="
input bool   InpCAP_Enable      = true;    // Aktifkan batas posisi searah
input int    InpCAP_MaxSameDir  = 4;       // Maksimum posisi BUY (atau SELL) terbuka sekaligus, semua modul (0 = tanpa batas)
bool CAP_Allowed(const bool isBuy);        // definisi ada setelah blok GMP

//+------------------------------------------------------------------+
//| [NEWS] FILTER BERITA (v3.7)                                      |
//|  Memblok ENTRY BARU semua modul di sekitar event yang dipilih    |
//|  (default: CPI, Nonfarm Payrolls, keputusan/konferensi pers      |
//|  FOMC). Posisi yang sudah terbuka TIDAK disentuh.                |
//|  Sumber: file CSV kalender (kolom Time, Event; waktu SERVER).    |
//|  Tester MT5 tidak mendukung kalender bawaan, jadi file dibaca.   |
//+------------------------------------------------------------------+
input group "=== [NEWS] FILTER BERITA (v3.7) ==="
input bool   InpNews_Enable    = true;                  // Aktifkan filter berita (blok entry baru, semua modul)
input string InpNews_File      = "news_export.csv";      // Nama file kalender (MQL5\Files atau Common\Files). Tester: otomatis lewat tester_file
input string InpNews_Keywords1 = "cpi,nonfarm payrolls"; // Grup 1: kata kunci nama event (pisah koma, tidak peka huruf besar/kecil)
input int    InpNews_Before1   = 15;                     // Grup 1: menit diblok SEBELUM rilis
input int    InpNews_After1    = 60;                     // Grup 1: menit diblok SESUDAH rilis
input string InpNews_Keywords2 = "fed interest rate decision,fomc statement,fomc press conference,fomc economic projections"; // Grup 2 (FOMC)
input int    InpNews_Before2   = 15;                     // Grup 2: menit sebelum
input int    InpNews_After2    = 90;                     // Grup 2: menit sesudah (mencakup konferensi pers)
input string InpNews_Keywords3 = "initial jobless claims";                     // Grup 3 (opsional, mis. "initial jobless claims")
input int    InpNews_Before3   = 5;                      // Grup 3: menit sebelum
input int    InpNews_After3    = 30;                     // Grup 3: menit sesudah
input int    InpNews_ShiftMin  = 0;                      // Geser waktu file (menit) bila jam server berbeda dengan jam file
input bool   InpNews_Log       = true;                   // Catat ke log saat entry mulai diblok

datetime g_newsS[];                // awal tiap interval blok (terurut, sudah digabung)
datetime g_newsE[];                // akhir tiap interval blok
int      g_newsN        = 0;
datetime g_newsLastEv   = 0;       // waktu rilis terakhir di file (yang cocok)
int      g_newsLogIdx   = -1;
bool     g_newsEndWarn  = false;

//+------------------------------------------------------------------+
//| [v3.8] PERBAIKAN                                                 |
//+------------------------------------------------------------------+
input group "=== [v3.8] PERBAIKAN ==="
input bool   InpRisk_RejectOverMinLot = true;  // Tolak entry jika lot minimum melebihi batas risiko (TBO/ARB/ASB, auto lot)
input double InpRisk_MinLotTol        = 1.5;   // Toleransi: risiko lot minimum <= budget x ini
input double InpCHASE_MaxRange        = 0.25;  // ARB/ASB: jarak maks dari level breakout (x lebar range; 0 = off)
input double InpDUP_ASBFactor         = 1.0;   // Pengali lot ASB bila ARB sudah punya posisi searah (1 = biasa, 0 = skip)
input bool   InpCash_Adjust           = true;  // Deposit/withdraw tidak dihitung sebagai profit/drawdown
input bool   InpNews_UseLiveCalendar  = true;  // Live: pakai kalender ekonomi MT5 (tester tetap pakai CSV)
input bool   InpNews_FailSafe         = true;  // Live: blok entry baru bila kalender tidak tersedia

// true = lot minimum masih dalam batas risiko
bool RISK_MinLotOK(const double riskMoney, const double lossPerLot)
{
   if(!InpRisk_RejectOverMinLot) return true;
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   return (minLot * lossPerLot <= riskMoney * InpRisk_MinLotTol);
}

// true = harga belum terlalu jauh dari level breakout
bool CHASE_OK(const double price, const double level, const double width, const bool isBuy)
{
   if(InpCHASE_MaxRange <= 0.0) return true;
   double dist = isBuy ? (price - level) : (level - price);
   return (dist <= InpCHASE_MaxRange * width);
}

// log maksimal 1x per bar M5 per pesan
datetime g_v38LogBar = 0;
string   g_v38LogMsg = "";
void V38_Log(const string msg)
{
   datetime b = iTime(_Symbol, PERIOD_M5, 0);
   if(b == g_v38LogBar && msg == g_v38LogMsg) return;
   g_v38LogBar = b;
   g_v38LogMsg = msg;
   Print(msg);
}

int NEWS_SplitKw(const string list, string &out[])
{
   int n = StringSplit(list, ',', out);
   if(n < 0) n = 0;
   int k = 0;
   for(int i = 0; i < n; i++)
   {
      string s = out[i];
      StringTrimLeft(s); StringTrimRight(s); StringToLower(s);
      if(StringLen(s) > 0) { out[k] = s; k++; }
   }
   return k;
}

bool NEWS_Match(const string evLower, const string &kw[], const int n)
{
   for(int i = 0; i < n; i++)
      if(StringFind(evLower, kw[i]) >= 0) return true;
   return false;
}

// urutkan dan gabungkan interval blok
void NEWS_Build(datetime &rs[], datetime &re[], const int cnt)
{
   // urutkan menurut awal interval (insertion sort), lalu gabungkan yang tumpang tindih
   for(int i = 1; i < cnt; i++)
   {
      datetime ks = rs[i], ke = re[i];
      int j = i - 1;
      while(j >= 0 && rs[j] > ks) { rs[j + 1] = rs[j]; re[j + 1] = re[j]; j--; }
      rs[j + 1] = ks; re[j + 1] = ke;
   }
   ArrayResize(g_newsS, cnt); ArrayResize(g_newsE, cnt);
   int m = 0;
   for(int i = 0; i < cnt; i++)
   {
      if(m > 0 && rs[i] <= g_newsE[m - 1])
      {
         if(re[i] > g_newsE[m - 1]) g_newsE[m - 1] = re[i];
      }
      else { g_newsS[m] = rs[i]; g_newsE[m] = re[i]; m++; }
   }
   g_newsN = m;
   ArrayResize(g_newsS, m); ArrayResize(g_newsE, m);
}

bool NEWS_Load()
{
   g_newsN = 0; g_newsLastEv = 0; g_newsLogIdx = -1; g_newsEndWarn = false;
   ArrayResize(g_newsS, 0); ArrayResize(g_newsE, 0);

   int h = FileOpen(InpNews_File, FILE_READ | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE) h = FileOpen(InpNews_File, FILE_READ | FILE_TXT | FILE_ANSI | FILE_COMMON);
   if(h == INVALID_HANDLE)
   {
      PrintFormat("NEWS: gagal membuka '%s' (error %d). Taruh file di MQL5\\Files atau Common\\Files.", InpNews_File, GetLastError());
      return false;
   }

   string kw1[], kw2[], kw3[];
   int n1 = NEWS_SplitKw(InpNews_Keywords1, kw1);
   int n2 = NEWS_SplitKw(InpNews_Keywords2, kw2);
   int n3 = NEWS_SplitKw(InpNews_Keywords3, kw3);

   datetime rs[], re[];
   int cnt = 0, rows = 0, iT = 0, iE = 3;

   // baris pertama = header; cari indeks kolom Time dan Event
   if(!FileIsEnding(h))
   {
      string hd = FileReadString(h);
      string hf[];
      int nh = StringSplit(hd, ',', hf);
      for(int i = 0; i < nh; i++)
      {
         string c = hf[i];
         StringTrimRight(c); StringToLower(c);
         if(StringFind(c, "time") >= 0 && StringFind(c, "price") < 0 && StringFind(c, "spread") < 0) iT = i;
         if(c == "event") iE = i;
      }
   }

   while(!FileIsEnding(h))
   {
      string line = FileReadString(h);
      StringTrimRight(line);
      if(StringLen(line) < 16) continue;
      string f[];
      int nf = StringSplit(line, ',', f);
      if(nf <= iE || nf <= iT) continue;
      rows++;

      string ev = f[iE];
      StringToLower(ev);
      int before = 0, after = 0;
      bool hit = false;
      if(n2 > 0 && NEWS_Match(ev, kw2, n2))      { before = InpNews_Before2; after = InpNews_After2; hit = true; }
      else if(n1 > 0 && NEWS_Match(ev, kw1, n1)) { before = InpNews_Before1; after = InpNews_After1; hit = true; }
      else if(n3 > 0 && NEWS_Match(ev, kw3, n3)) { before = InpNews_Before3; after = InpNews_After3; hit = true; }
      if(!hit) continue;

      datetime t = StringToTime(f[iT]);
      if(t <= 0) continue;
      t += (datetime)(InpNews_ShiftMin * 60);
      if(t > g_newsLastEv) g_newsLastEv = t;

      ArrayResize(rs, cnt + 1); ArrayResize(re, cnt + 1);
      rs[cnt] = t - (datetime)(before * 60);
      re[cnt] = t + (datetime)(after * 60);
      cnt++;
   }
   FileClose(h);
   if(cnt == 0)
   {
      PrintFormat("NEWS: tidak ada event yang cocok di '%s' (%d baris dibaca). Periksa kata kunci.", InpNews_File, rows);
      return false;
   }

   NEWS_Build(rs, re, cnt);
   PrintFormat("NEWS: %d event cocok -> %d interval blok | event terakhir di file: %s", cnt, g_newsN, TimeToString(g_newsLastEv, TIME_DATE | TIME_MINUTES));
   return true;
}

bool     g_newsLive      = false;  // true = sumber kalender MT5 (bukan CSV)
datetime g_newsLiveOk    = 0;      // waktu muat kalender terakhir yang berhasil
datetime g_newsLiveTry   = 0;
bool     g_newsAlerted   = false;

bool NEWS_LoadLive()
{
   string kw1[], kw2[], kw3[];
   int n1 = NEWS_SplitKw(InpNews_Keywords1, kw1);
   int n2 = NEWS_SplitKw(InpNews_Keywords2, kw2);
   int n3 = NEWS_SplitKw(InpNews_Keywords3, kw3);

   datetime now = TimeTradeServer();
   MqlCalendarValue v[];
   CalendarValueHistory(v, now - 86400, now + 35 * 86400, "US", "USD");
   int total = ArraySize(v);

   datetime rs[], re[];
   int cnt = 0;
   datetime lastEv = 0;
   for(int i = 0; i < total; i++)
   {
      MqlCalendarEvent e;
      if(!CalendarEventById(v[i].event_id, e)) continue;
      string ev = e.name;
      StringToLower(ev);
      int before = 0, after = 0;
      if(n2 > 0 && NEWS_Match(ev, kw2, n2))      { before = InpNews_Before2; after = InpNews_After2; }
      else if(n1 > 0 && NEWS_Match(ev, kw1, n1)) { before = InpNews_Before1; after = InpNews_After1; }
      else if(n3 > 0 && NEWS_Match(ev, kw3, n3)) { before = InpNews_Before3; after = InpNews_After3; }
      else continue;
      if(v[i].time > lastEv) lastEv = v[i].time;
      ArrayResize(rs, cnt + 1); ArrayResize(re, cnt + 1);
      rs[cnt] = v[i].time - (datetime)(before * 60);
      re[cnt] = v[i].time + (datetime)(after * 60);
      cnt++;
   }
   if(cnt == 0)
   {
      PrintFormat("NEWS: kalender MT5 tidak memberi event yang cocok (%d event dibaca). Cek koneksi dan bahasa terminal (harus English).", total);
      return false;
   }
   g_newsLastEv = lastEv;
   g_newsLogIdx = -1;
   NEWS_Build(rs, re, cnt);
   g_newsLiveOk = now;
   PrintFormat("NEWS: kalender MT5 dimuat, %d event cocok -> %d interval blok", cnt, g_newsN);
   return true;
}

// muat ulang tiap 6 jam (tiap 5 menit bila gagal). false = data tidak layak dipakai
bool NEWS_LiveRefresh(const datetime now)
{
   bool fresh = (g_newsLiveOk > 0 && now - g_newsLiveOk < 6 * 3600);
   if(!fresh && now - g_newsLiveTry >= 300)
   {
      g_newsLiveTry = now;
      NEWS_LoadLive();
   }
   return (g_newsLiveOk > 0 && now - g_newsLiveOk < 86400);
}

bool NEWS_IsBlocked(const datetime now)
{
   if(!InpNews_Enable) return false;
   if(g_newsLive && !NEWS_LiveRefresh(now) && InpNews_FailSafe)
   {
      V38_Log("NEWS: kalender tidak tersedia -> entry baru diblok (fail-safe)");
      if(!g_newsAlerted) { g_newsAlerted = true; Alert("EA: kalender berita tidak tersedia, entry baru diblok."); }
      return true;
   }
   if(g_newsN == 0) return false;

   // cari interval terakhir yang awalnya <= now (pencarian biner)
   int lo = 0, hi = g_newsN - 1, idx = -1;
   while(lo <= hi)
   {
      int mid = (lo + hi) / 2;
      if(g_newsS[mid] <= now) { idx = mid; lo = mid + 1; }
      else hi = mid - 1;
   }
   if(idx >= 0 && now <= g_newsE[idx])
   {
      if(InpNews_Log && idx != g_newsLogIdx)
      {
         g_newsLogIdx = idx;
         PrintFormat("NEWS: entry baru diblok %s s/d %s", TimeToString(g_newsS[idx], TIME_DATE | TIME_MINUTES), TimeToString(g_newsE[idx], TIME_DATE | TIME_MINUTES));
      }
      return true;
   }
   if(!g_newsLive && !g_newsEndWarn && now > g_newsLastEv + 86400)
   {
      g_newsEndWarn = true;
      PrintFormat("NEWS: PERINGATAN - waktu sekarang melewati event terakhir di file (%s). Perbarui file kalender.", TimeToString(g_newsLastEv, TIME_DATE | TIME_MINUTES));
   }
   return false;
}


//+------------------------------------------------------------------+
//| MASTER                                                           |
//+------------------------------------------------------------------+
input group "=== 0. MASTER (aktif/nonaktif modul) ==="
input bool InpEnableTBO = true;   // Aktifkan modul Trend Breakout H1
input bool InpEnableARB = true;   // Aktifkan modul Asian Range Breakout
input bool InpGuardPerModule = true; // Proteksi risiko dihitung dari P/L tiap modul sendiri (false = equity seluruh akun, seperti v1)

//+------------------------------------------------------------------+
//| HELPER P/L PER MODUL (dipisah via Magic Number)                  |
//+------------------------------------------------------------------+
// Realized P/L (profit + swap + komisi + fee) deal milik magic sejak waktu 'from'
double ModuleRealizedPnL(const ulong magic, const datetime since)
{
   if(!HistorySelect(since, TimeCurrent() + 60)) return 0.0;
   double sum = 0.0;
   int total = HistoryDealsTotal();
   for(int i = total - 1; i >= 0; i--)
   {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0) continue;
      if((ulong)HistoryDealGetInteger(tk, DEAL_MAGIC) != magic) continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol) continue;
      long entry = HistoryDealGetInteger(tk, DEAL_ENTRY);
      sum += HistoryDealGetDouble(tk, DEAL_COMMISSION) + HistoryDealGetDouble(tk, DEAL_SWAP) + HistoryDealGetDouble(tk, DEAL_FEE);
      if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_OUT_BY || entry == DEAL_ENTRY_INOUT)
         sum += HistoryDealGetDouble(tk, DEAL_PROFIT);
   }
   return sum;
}

// Floating P/L posisi terbuka milik magic
double ModuleFloatingPnL(const ulong magic)
{
   double sum = 0.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != magic) continue;
      sum += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
   }
   return sum;
}

// Awal bulan (00:00 tanggal 1) waktu server
datetime ModuleMonthStart(const datetime t)
{
   MqlDateTime d;
   TimeToStruct(t, d);
   d.day = 1; d.hour = 0; d.min = 0; d.sec = 0;
   return StructToTime(d);
}


//##################################################################
//##  MODUL 1: TBO - TREND BREAKOUT H1
//##################################################################
//+------------------------------------------------------------------+
//| ENUM TRAILING MODE                                               |
//+------------------------------------------------------------------+
enum ENUM_TBO_TRAIL_MODE
{
   TBO_TRAIL_OFF         = 0, // OFF — Tidak ada trailing, pakai TP fix
   TBO_TRAIL_CLASSIC     = 1, // CLASSIC — SL ikut harga setiap tick
   TBO_TRAIL_BREAKEVEN   = 2, // BREAKEVEN — Geser ke BE dulu lalu trailing
   TBO_TRAIL_MULTI_STAGE = 3, // MULTI-STAGE — Akselerasi bertingkat 2 stage (RECOMMENDED)
   TBO_TRAIL_R_STAGE     = 4  // R-STAGE — (v3.3) Seperti MULTI-STAGE, tapi aktivasi/jarak/step dalam kelipatan R (jarak SL awal = ATR x SLMultiplier)
};

//+------------------------------------------------------------------+
//| INPUTS                                                           |
//+------------------------------------------------------------------+
input group "=== [TBO] 1. Breakout (Donchian) ==="
input ENUM_TIMEFRAMES InpTBO_TF = PERIOD_H1; // Timeframe strategi TBO (tetap H1, bebas dari TF chart)
input int    InpTBO_DonchianN            = 15;      // Lookback N bar untuk level breakout
input bool   InpTBO_RequireFresh         = true;    // Breakout baru (close bar sebelumnya belum lewat level)
input int    InpTBO_ATRPeriod            = 14;      // ATR Period (untuk SL)

input group "=== [TBO] 2. HTF Trend Alignment (EMA cepat vs lambat) ==="
input bool   InpTBO_UseHTFTrend          = true;    // Gunakan filter tren HTF?
input int    InpTBO_HTFMinAligned        = 2;       // Min jumlah TF searah (1-3)
input ENUM_TIMEFRAMES InpTBO_HTF1TF      = PERIOD_H1;  // TF 1
input int    InpTBO_HTF1Fast             = 50;      // TF 1: EMA cepat
input int    InpTBO_HTF1Slow             = 200;     // TF 1: EMA lambat
input ENUM_TIMEFRAMES InpTBO_HTF2TF      = PERIOD_H4;  // TF 2
input int    InpTBO_HTF2Fast             = 50;      // TF 2: EMA cepat
input int    InpTBO_HTF2Slow             = 200;     // TF 2: EMA lambat
input ENUM_TIMEFRAMES InpTBO_HTF3TF      = PERIOD_D1;  // TF 3
input int    InpTBO_HTF3Fast             = 20;      // TF 3: EMA cepat
input int    InpTBO_HTF3Slow             = 50;      // TF 3: EMA lambat

input group "=== [TBO] 2b. Short Entry Filter (lebih strict untuk short) ==="
input bool   InpTBO_UseStrictShort       = true;    // Gunakan filter ketat untuk short?
input int    InpTBO_ShortMinAligned      = 3;       // Short: Min TF searah (1-3, lebih strict dari long)

input group "=== [TBO] 2c. Buy Entry Filter (v3.3) ==="
input int    InpTBO_BuyMinAligned        = 0;       // Buy: Min TF searah (1-3). 0 = ikut InpTBO_HTFMinAligned (perilaku lama)

input group "=== [TBO] 3. SL & TP ==="
input double InpTBO_SLMultiplier         = 4.5;     // SL = ATR x ini
input double InpTBO_TPRiskReward         = 1.1;     // TP = SL x ini (dipakai bila trailing OFF)

input group "=== [TBO] 4. Trailing Stop ==="
input ENUM_TBO_TRAIL_MODE InpTBO_TrailMode   = TBO_TRAIL_BREAKEVEN; // Mode Trailing Stop
input double InpTBO_TrailDistancePips    = 8000.0;  // [CLASSIC/BE] Jarak trailing (pips)
input double InpTBO_TrailActivatePips    = 8000.0;   // [CLASSIC/BE] Profit min aktifkan (pips)
input double InpTBO_BEOffsetPips         = 500.0;    // [BREAKEVEN] Offset BE (pips)

input group "=== [TBO] 4b. Multi-Stage Trailing (TBO_TRAIL_MULTI_STAGE) ==="
input double InpTBO_Stage1ActivatePips   = 8000.0;   // Stage 1: Profit pemicu (pips). 1 pip = 0.01 pada XAUUSDc (1000 pip = $10)
input double InpTBO_Stage1DistancePips   = 8000.0;    // Stage 1: Jarak SL (pips). Lebar untuk tren awal
input double InpTBO_Stage1StepPips       = 800.0;    // Stage 1: Langkah minimum SL (pips)
input double InpTBO_Stage2ActivatePips   = 20000.0;   // Stage 2: Profit pemicu (pips). 2000 pip = $20 pada XAUUSDc
input double InpTBO_Stage2DistancePips   = 8000.0;    // Stage 2: Jarak SL ketat (pips). Exit presisi
input double InpTBO_Stage2StepPips       = 800.0;    // Stage 2: Langkah akselerasi (pips)

input group "=== [TBO] 4c. R-Stage Trailing (TBO_TRAIL_R_STAGE) (v3.3) ==="
input double InpTBO_RStage1ActivateR     = 1.0;     // Stage 1: aktif saat profit >= x R (1R = jarak SL awal)
input double InpTBO_RStage1DistR         = 1.0;     // Stage 1: jarak SL dari harga (x R)
input double InpTBO_RStage1StepR         = 0.10;    // Stage 1: langkah minimum geser SL (x R)
input double InpTBO_RStage2ActivateR     = 2.0;     // Stage 2: aktif saat profit >= x R
input double InpTBO_RStage2DistR         = 0.6;     // Stage 2: jarak SL dari harga (x R), lebih ketat dari Stage 1
input double InpTBO_RStage2StepR         = 0.10;    // Stage 2: langkah minimum geser SL (x R)

input group "=== [TBO] 5. Partial Close ==="
input bool   InpTBO_UsePartialClose      = false;   // Aktifkan partial close?
input double InpTBO_PartialProfitPips    = 15.0;   // Profit untuk partial close (pips)
input double InpTBO_PartialClosePercent  = 50.0;   // Persentase lot yang di-close (%)

input group "=== [TBO] 6. Posisi ==="
input int    InpTBO_MaxPositions         = 1;      // Maks posisi terbuka bersamaan
input bool   InpTBO_SameDirOnly          = true;   // Posisi tambahan harus searah posisi yang ada

input group "=== [TBO] 7. Lot & Risk ==="
input double InpTBO_LotSize              = 0.05;   // Fixed lot (jika auto lot mati)
input bool   InpTBO_UseAutoLot           = true;   // Auto lot berdasarkan risk?
input double InpTBO_RiskPercent          = 1.5;    // Risk per trade (% balance)
input double InpTBO_MaxLot               = 5.0;    // Batas lot maksimum (0 = tanpa batas)
input double InpTBO_MaxFixedLotRiskPct   = 8.0;    // Guard: tolak entry jika lot tetap berisiko > % balance (SL penuh)

input group "=== [TBO] 8. Jam Entry (server time) ==="
input bool   InpTBO_UseTimeFilter        = true;   // Gunakan filter jam?
input int    InpTBO_StartHour            = 15;     // Jam mulai entry (waktu server broker)
input int    InpTBO_EndHour              = 13;     // Jam akhir entry (tidak termasuk)

input group "=== [TBO] 8b. News Time Filter (blok entry jam volatile) ==="
input bool   InpTBO_UseNewsTimeFilter    = false;  // Blok entry di jam tertentu (news time)?
input int    InpTBO_NewsBlockHour1       = 15;     // Jam blok 1 (jam SERVER; Exness = GMT+0)
input int    InpTBO_NewsBlockHour2       = 17;     // Jam blok 2 (jam SERVER; Exness = GMT+0)
input int    InpTBO_NewsBlockHour3       = -1;     // Jam blok 3 (-1 = nonaktif)

input group "=== [TBO] 9. Proteksi ==="
input bool   InpTBO_UseMonthlyStop       = true;   // Stop entry baru jika rugi bulanan melewati batas
input double InpTBO_MonthlyLossPct       = 10.0;    // Batas rugi bulanan (% equity awal bulan)
input int    InpTBO_MaxSpreadPips        = 30;     // Spread maksimum (pips, 0 = nonaktif)

input group "=== [TBO] 10. Friday Close Protection ==="
input bool   InpTBO_FridayCloseEnable    = true;   // Aktifkan force close Jumat?
input int    InpTBO_FridayNoEntryHour    = 18;     // Tidak ada entry baru Jumat mulai jam ini (server)
input int    InpTBO_FridayCloseHour      = 20;     // Jam Jumat close posisi (waktu server broker)

input group "=== [TBO] 11. Sistem ==="
input ulong  InpTBO_MagicNumber          = 99215;  // Magic Number
input int    InpTBO_Slippage             = 30;     // Slippage (points)
input bool   InpTBO_EnableAlerts         = false;  // Alert saat entry?

//+------------------------------------------------------------------+
//| GLOBALS                                                          |
//+------------------------------------------------------------------+
double   g_tbo_pipSize         = 0.0;
int      g_tbo_atrHandle       = INVALID_HANDLE;
int      g_tbo_htfFast[3]      = {INVALID_HANDLE, INVALID_HANDLE, INVALID_HANDLE};
int      g_tbo_htfSlow[3]      = {INVALID_HANDLE, INVALID_HANDLE, INVALID_HANDLE};
datetime g_tbo_lastBarTime     = 0;
int      g_tbo_monthKey        = 0;
double   g_tbo_monthStartEq    = 0.0;
bool     g_tbo_monthStopped    = false;
bool     g_tbo_beReached       = false;

// Tracking untuk partial close (agar hanya sekali per posisi)
struct TBO_PartialCloseRecord
{
   ulong ticket;
   bool  done;
};
TBO_PartialCloseRecord g_tbo_partialRecords[];

// (v3.3) Risiko awal (jarak SL awal, satuan harga) per posisi, dasar perhitungan R
struct TBO_RiskRecord
{
   ulong  ticket;
   double risk;
};
TBO_RiskRecord g_tbo_riskRecords[];

// Ambil jarak SL awal posisi. Dicatat sekali saat posisi pertama kali dikelola
// (sebelum trailing menggeser SL). Fallback bila SL kosong: ATR(bar sinyal) x SLMultiplier.
double TBO_GetInitialRisk(const ulong ticket, const double openPrice, const double curSL)
{
   int n = ArraySize(g_tbo_riskRecords);
   for(int i = 0; i < n; i++)
      if(g_tbo_riskRecords[i].ticket == ticket)
         return g_tbo_riskRecords[i].risk;

   double risk = 0.0;
   if(curSL > 0.0)
      risk = MathAbs(openPrice - curSL);
   if(risk <= 0.0)
   {
      double atrBuf[];
      ArraySetAsSeries(atrBuf, true);
      if(CopyBuffer(g_tbo_atrHandle, 0, 1, 1, atrBuf) >= 1)
         risk = atrBuf[0] * InpTBO_SLMultiplier;
   }
   if(risk <= 0.0)
      return 0.0;

   // buang catatan posisi yang sudah tertutup agar array tidak membesar
   if(n >= 20)
   {
      int w = 0;
      for(int i = 0; i < n; i++)
      {
         if(PositionSelectByTicket(g_tbo_riskRecords[i].ticket))
         {
            g_tbo_riskRecords[w] = g_tbo_riskRecords[i];
            w++;
         }
      }
      ArrayResize(g_tbo_riskRecords, w);
      n = w;
      // PositionSelectByTicket mengubah posisi terpilih; pilih ulang posisi yang sedang dikelola
      PositionSelectByTicket(ticket);
   }

   ArrayResize(g_tbo_riskRecords, n + 1);
   g_tbo_riskRecords[n].ticket = ticket;
   g_tbo_riskRecords[n].risk   = risk;
   PrintFormat("R-STAGE | Ticket=%I64u | 1R = %.2f harga (%.0f pips)", ticket, risk, risk / g_tbo_pipSize);
   return risk;
}

//+------------------------------------------------------------------+
//| OnInit                                                           |
//+------------------------------------------------------------------+
int TBO_Init()
{
   if(InpTBO_DonchianN < 2)
   {
      Print("ERROR: InpTBO_DonchianN minimal 2");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpTBO_HTFMinAligned < 1 || InpTBO_HTFMinAligned > 3)
   {
      Print("ERROR: InpTBO_HTFMinAligned harus 1-3");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpTBO_ShortMinAligned < 1 || InpTBO_ShortMinAligned > 3)
   {
      Print("ERROR: InpTBO_ShortMinAligned harus 1-3");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpTBO_BuyMinAligned < 0 || InpTBO_BuyMinAligned > 3)
   {
      Print("ERROR: InpTBO_BuyMinAligned harus 0-3 (0 = ikut InpTBO_HTFMinAligned)");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpTBO_SLMultiplier <= 0.0 || InpTBO_TPRiskReward <= 0.0)
   {
      Print("ERROR: SL multiplier dan TP risk-reward harus > 0");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpTBO_TrailMode == TBO_TRAIL_R_STAGE)
   {
      if(InpTBO_RStage1ActivateR <= 0.0 || InpTBO_RStage1DistR <= 0.0 || InpTBO_RStage1StepR <= 0.0 ||
         InpTBO_RStage2ActivateR <= 0.0 || InpTBO_RStage2DistR <= 0.0 || InpTBO_RStage2StepR <= 0.0)
      {
         Print("ERROR: semua parameter R-Stage (aktivasi, jarak, step) harus > 0");
         return INIT_PARAMETERS_INCORRECT;
      }
      if(InpTBO_RStage2ActivateR <= InpTBO_RStage1ActivateR)
      {
         Print("ERROR: InpTBO_RStage2ActivateR harus lebih besar dari InpTBO_RStage1ActivateR");
         return INIT_PARAMETERS_INCORRECT;
      }
   }
   if(InpTBO_TrailMode == TBO_TRAIL_MULTI_STAGE && InpTBO_Stage2ActivatePips <= InpTBO_Stage1ActivatePips)
   {
      Print("ERROR: InpTBO_Stage2ActivatePips harus lebih besar dari InpTBO_Stage1ActivatePips");
      return INIT_PARAMETERS_INCORRECT;
   }

   tboTrade.SetExpertMagicNumber(InpTBO_MagicNumber);
   tboTrade.SetDeviationInPoints(InpTBO_Slippage);

   uint filling = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((filling & SYMBOL_FILLING_IOC) != 0)
      tboTrade.SetTypeFilling(ORDER_FILLING_IOC);
   else if((filling & SYMBOL_FILLING_FOK) != 0)
      tboTrade.SetTypeFilling(ORDER_FILLING_FOK);
   else
      tboTrade.SetTypeFilling(ORDER_FILLING_RETURN);

   if(!tboSymb.Name(_Symbol))
   {
      Print("ERROR: Symbol initialization failed");
      return INIT_FAILED;
   }
   tboSymb.Refresh();

   g_tbo_pipSize = (_Digits == 2 || _Digits == 3 || _Digits == 5) ? _Point * 10.0 : _Point;
   if(g_tbo_pipSize <= 0.0) g_tbo_pipSize = _Point;

   {
      double spreadPrice = (double)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) * _Point;
      PrintFormat("UNIT | 1 pip EA = %.4f harga | spread sekarang = %.2f | Stage1 aktif=%.2f jarak=%.2f | Stage2 aktif=%.2f jarak=%.2f | Partial=%.2f",
                  g_tbo_pipSize, spreadPrice,
                  InpTBO_Stage1ActivatePips*g_tbo_pipSize, InpTBO_Stage1DistancePips*g_tbo_pipSize,
                  InpTBO_Stage2ActivatePips*g_tbo_pipSize, InpTBO_Stage2DistancePips*g_tbo_pipSize,
                  InpTBO_PartialProfitPips*g_tbo_pipSize);
      if(InpTBO_TrailMode == TBO_TRAIL_MULTI_STAGE && spreadPrice > 0.0 && InpTBO_Stage1ActivatePips*g_tbo_pipSize < 3.0*spreadPrice)
         Print("PERINGATAN: ambang trailing Stage1 < 3x spread. Posisi akan keluar dalam hitungan detik. Periksa skala pip (1000 pip = $10 di XAUUSDc).");
      if(InpTBO_UsePartialClose && spreadPrice > 0.0 && InpTBO_PartialProfitPips*g_tbo_pipSize < 3.0*spreadPrice)
         Print("PERINGATAN: target partial close < 3x spread.");
      if(!InpTBO_UseAutoLot)
         PrintFormat("PERINGATAN: lot tetap %.2f. Risiko implisit per entry dibatasi %.1f%% balance.", InpTBO_LotSize, InpTBO_MaxFixedLotRiskPct);
   }

   g_tbo_atrHandle = iATR(_Symbol, InpTBO_TF, InpTBO_ATRPeriod);
   if(g_tbo_atrHandle == INVALID_HANDLE)
   {
      Print("ERROR: Failed to create ATR handle");
      return INIT_FAILED;
   }

   if(InpTBO_UseHTFTrend)
   {
      ENUM_TIMEFRAMES tfs[3];
      int fs[3];
      int ss[3];
      tfs[0] = InpTBO_HTF1TF; fs[0] = InpTBO_HTF1Fast; ss[0] = InpTBO_HTF1Slow;
      tfs[1] = InpTBO_HTF2TF; fs[1] = InpTBO_HTF2Fast; ss[1] = InpTBO_HTF2Slow;
      tfs[2] = InpTBO_HTF3TF; fs[2] = InpTBO_HTF3Fast; ss[2] = InpTBO_HTF3Slow;
      for(int k = 0; k < 3; k++)
      {
         g_tbo_htfFast[k] = iMA(_Symbol, tfs[k], fs[k], 0, MODE_EMA, PRICE_CLOSE);
         g_tbo_htfSlow[k] = iMA(_Symbol, tfs[k], ss[k], 0, MODE_EMA, PRICE_CLOSE);
         if(g_tbo_htfFast[k] == INVALID_HANDLE || g_tbo_htfSlow[k] == INVALID_HANDLE)
         {
            PrintFormat("ERROR: Failed to create HTF EMA handle for TF #%d", k + 1);
            return INIT_FAILED;
         }
      }
   }

   ArrayResize(g_tbo_partialRecords, 0);
   ArrayResize(g_tbo_riskRecords, 0);

   PrintFormat("EA Trend Breakout v2.00 IMPROVED | %s | TF=%s | N=%d | SL=%.2f ATR | TP=%.2fR | Trail=%s",
               _Symbol, EnumToString(InpTBO_TF), InpTBO_DonchianN,
               InpTBO_SLMultiplier, InpTBO_TPRiskReward, EnumToString(InpTBO_TrailMode));
   PrintFormat("Multi-Stage: S1[>=%.0fpips dist=%.0f] S2[>=%.0fpips dist=%.0f] | Partial: %s @ %.0fpips %.0f%%",
               InpTBO_Stage1ActivatePips, InpTBO_Stage1DistancePips,
               InpTBO_Stage2ActivatePips, InpTBO_Stage2DistancePips,
               InpTBO_UsePartialClose ? "ON" : "OFF", InpTBO_PartialProfitPips, InpTBO_PartialClosePercent);
   if(InpTBO_TrailMode == TBO_TRAIL_R_STAGE)
      PrintFormat("R-Stage: S1[>=%.2fR dist=%.2fR step=%.2fR] S2[>=%.2fR dist=%.2fR step=%.2fR]",
                  InpTBO_RStage1ActivateR, InpTBO_RStage1DistR, InpTBO_RStage1StepR,
                  InpTBO_RStage2ActivateR, InpTBO_RStage2DistR, InpTBO_RStage2StepR);
   PrintFormat("HTF=%s (Long min %d/3, Short min %d/3) | Risk=%.2f%% | Friday Close=%s @ %02d:00 | Magic=%d",
               InpTBO_UseHTFTrend ? "ON" : "OFF", (InpTBO_BuyMinAligned > 0 ? InpTBO_BuyMinAligned : InpTBO_HTFMinAligned),
               InpTBO_UseStrictShort ? InpTBO_ShortMinAligned : InpTBO_HTFMinAligned,
               InpTBO_RiskPercent, InpTBO_FridayCloseEnable ? "ON" : "OFF", InpTBO_FridayCloseHour, (int)InpTBO_MagicNumber);

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| OnDeinit                                                         |
//+------------------------------------------------------------------+
void TBO_Deinit()
{
   if(g_tbo_atrHandle != INVALID_HANDLE)
      IndicatorRelease(g_tbo_atrHandle);
   for(int k = 0; k < 3; k++)
   {
      if(g_tbo_htfFast[k] != INVALID_HANDLE) IndicatorRelease(g_tbo_htfFast[k]);
      if(g_tbo_htfSlow[k] != INVALID_HANDLE) IndicatorRelease(g_tbo_htfSlow[k]);
   }
}

//+------------------------------------------------------------------+
//| Hitung posisi terbuka milik EA ini                               |
//+------------------------------------------------------------------+
int TBO_CountMyPositions(int &buys, int &sells)
{
   buys = 0;
   sells = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpTBO_MagicNumber) continue;
      long ptype = PositionGetInteger(POSITION_TYPE);
      if(ptype == POSITION_TYPE_BUY)  buys++;
      if(ptype == POSITION_TYPE_SELL) sells++;
   }
   return buys + sells;
}

//+------------------------------------------------------------------+
//| Filter jam (server time), mendukung rentang yang melewati 00:00  |
//+------------------------------------------------------------------+
bool TBO_IsTimeAllowed()
{
   if(NEWS_IsBlocked(TimeCurrent())) return false;   // v3.7: filter berita
   if(!InpTBO_UseTimeFilter) return true;

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int h = dt.hour;

   // Cek news time filter
   if(InpTBO_UseNewsTimeFilter)
   {
      if(h == InpTBO_NewsBlockHour1 || h == InpTBO_NewsBlockHour2 ||
         (InpTBO_NewsBlockHour3 >= 0 && h == InpTBO_NewsBlockHour3))
         return false;
   }

   if(InpTBO_StartHour == InpTBO_EndHour) return true;
   if(InpTBO_StartHour < InpTBO_EndHour)
      return (h >= InpTBO_StartHour && h < InpTBO_EndHour);
   return (h >= InpTBO_StartHour || h < InpTBO_EndHour);
}

//+------------------------------------------------------------------+
//| Proteksi rugi bulanan                                            |
//+------------------------------------------------------------------+
bool TBO_IsMonthlyStopActive()
{
   if(!InpTBO_UseMonthlyStop) return false;

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int key = dt.year * 100 + dt.mon;
   double eq = CMB_Equity();

   if(key != g_tbo_monthKey)
   {
      g_tbo_monthKey     = key;
      g_tbo_monthStartEq = eq;
      g_tbo_monthStopped = false;
   }
   if(g_tbo_monthStopped) return true;

   if(g_tbo_monthStartEq > 0.0)
   {
      double lossAmt = g_tbo_monthStartEq - eq;           // v1: seluruh akun
      if(InpGuardPerModule)                               // v2: P/L modul TBO saja
         lossAmt = -(ModuleRealizedPnL(InpTBO_MagicNumber, ModuleMonthStart(TimeCurrent()))
                     + ModuleFloatingPnL(InpTBO_MagicNumber));
      double lossPct = lossAmt / g_tbo_monthStartEq * 100.0;
      if(lossPct >= InpTBO_MonthlyLossPct)
      {
         g_tbo_monthStopped = true;
         PrintFormat("MONTHLY STOP | Rugi bulan ini %.2f%% >= %.2f%% (%s), entry baru TBO dihentikan sampai bulan depan",
                     lossPct, InpTBO_MonthlyLossPct, InpGuardPerModule ? "modul TBO" : "seluruh akun");
         return true;
      }
   }
   return false;
}

//+------------------------------------------------------------------+
//| Friday Close Protection                                          |
//+------------------------------------------------------------------+
void TBO_ManageFridayClose()
{
   if(!InpTBO_FridayCloseEnable) return;

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);

   // Cek apakah Jumat dan jam >= jam close
   if(dt.day_of_week != 5 || dt.hour < InpTBO_FridayCloseHour) return;

   // Cek apakah ada posisi
   bool found = false;
   for(int i = PositionsTotal()-1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(!PositionSelectByTicket(t)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpTBO_MagicNumber) continue;
      found = true;
      break;
   }
   if(!found) return;

   // (v2.1) tidak dibatasi sekali per minggu: posisi apa pun yang masih ada setelah jam close ikut ditutup

   PrintFormat("FRIDAY CLOSE | %02d:%02d >= %02d:00 | Closing all positions",
               dt.hour, dt.min, InpTBO_FridayCloseHour);

   for(int i = PositionsTotal()-1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(!PositionSelectByTicket(t)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpTBO_MagicNumber) continue;

      double profit = PositionGetDouble(POSITION_PROFIT);
      if(tboTrade.PositionClose(t))
         PrintFormat("FRIDAY CLOSE OK | Ticket=%d | Profit=%.2f", t, profit);
      else
         PrintFormat("FRIDAY CLOSE FAILED | Ticket=%d", t);
   }

   if(InpTBO_EnableAlerts) Alert("Friday Close executed.");
}

//+------------------------------------------------------------------+
//| Hitung lot                                                       |
//+------------------------------------------------------------------+
double TBO_CalcLotSize(double slDistancePrice)
{
   double lot = InpTBO_LotSize;

   if(InpTBO_UseAutoLot && slDistancePrice > 0.0)
   {
      double balance    = AccountInfoDouble(ACCOUNT_BALANCE);
      double riskAmount = balance * InpTBO_RiskPercent / 100.0;
      double tickValue  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      double tickSize   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);

      if(tickSize > 0.0 && tickValue > 0.0)
         lot = riskAmount / ((slDistancePrice / tickSize) * tickValue);
   }

   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   double ddtF = DDT_FactorFor(DDT_MOD_TBO);
   if(InpTBO_UseAutoLot && slDistancePrice > 0.0)
   {
      double tv = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      if(tv > 0.0 && ts > 0.0 &&
         !RISK_MinLotOK(AccountInfoDouble(ACCOUNT_BALANCE) * InpTBO_RiskPercent / 100.0 * ddtF, slDistancePrice / ts * tv))
         return 0.0;
   }
   if(ddtF < 1.0 && stepLot > 0.0)
      lot = MathRound(lot * ddtF / stepLot) * stepLot;

   if(stepLot > 0.0)
      lot = MathFloor(lot / stepLot + 1e-9) * stepLot;

   if(InpTBO_MaxLot > 0.0 && lot > InpTBO_MaxLot)
      lot = InpTBO_MaxLot;

   return NormalizeDouble(MathMax(minLot, MathMin(maxLot, lot)), 2);
}

//+------------------------------------------------------------------+
//| Filter tren HTF                                                  |
//|  BUY : EMA cepat > EMA lambat pada bar HTF yang sudah close      |
//|  SELL: EMA cepat < EMA lambat                                    |
//+------------------------------------------------------------------+
bool TBO_ValidateHTFTrend(bool isBuy, int minRequired)
{
   if(!InpTBO_UseHTFTrend) return true;

   int aligned = 0;
   for(int k = 0; k < 3; k++)
   {
      double fBuf[];
      double sBuf[];
      ArraySetAsSeries(fBuf, true);
      ArraySetAsSeries(sBuf, true);
      if(CopyBuffer(g_tbo_htfFast[k], 0, 1, 1, fBuf) < 1 ||
         CopyBuffer(g_tbo_htfSlow[k], 0, 1, 1, sBuf) < 1)
      {
         PrintFormat("HTF TREND | Data EMA TF #%d belum siap, entry ditahan", k + 1);
         return false;
      }
      if(isBuy && fBuf[0] > sBuf[0]) aligned++;
      if(!isBuy && fBuf[0] < sBuf[0]) aligned++;
   }
   return (aligned >= minRequired);
}

//+------------------------------------------------------------------+
//| Deteksi breakout Donchian pada bar sinyal (shift 1)              |
//|  Level = high tertinggi / low terendah dari bar shift 2..N+1     |
//+------------------------------------------------------------------+
bool TBO_CheckBreakout(bool &isBuy, bool &isSell)
{
   isBuy  = false;
   isSell = false;

   int need = InpTBO_DonchianN + 3;
   double hi[];
   double lo[];
   double cl[];
   ArraySetAsSeries(hi, true);
   ArraySetAsSeries(lo, true);
   ArraySetAsSeries(cl, true);

   if(CopyHigh(_Symbol, InpTBO_TF, 0, need, hi) < need) return false;
   if(CopyLow(_Symbol, InpTBO_TF, 0, need, lo) < need) return false;
   if(CopyClose(_Symbol, InpTBO_TF, 0, need, cl) < need) return false;

   double hh = hi[2];
   double ll = lo[2];
   for(int k = 3; k <= InpTBO_DonchianN + 1; k++)
   {
      if(hi[k] > hh) hh = hi[k];
      if(lo[k] < ll) ll = lo[k];
   }

   if(cl[1] > hh && (!InpTBO_RequireFresh || cl[2] <= hh))
      isBuy = true;
   if(cl[1] < ll && (!InpTBO_RequireFresh || cl[2] >= ll))
      isSell = true;

   return (isBuy || isSell);
}

//+------------------------------------------------------------------+
//| Partial Close Management                                         |
//+------------------------------------------------------------------+
void TBO_ManagePartialClose()
{
   if(!InpTBO_UsePartialClose) return;

   tboSymb.RefreshRates();
   double bid = tboSymb.Bid();
   double ask = tboSymb.Ask();

   for(int i = PositionsTotal()-1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpTBO_MagicNumber) continue;

      // Cek apakah sudah pernah partial close
      bool alreadyDone = false;
      for(int j = 0; j < ArraySize(g_tbo_partialRecords); j++)
      {
         if(g_tbo_partialRecords[j].ticket == ticket && g_tbo_partialRecords[j].done)
         {
            alreadyDone = true;
            break;
         }
      }
      if(alreadyDone) continue;

      ENUM_POSITION_TYPE pType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double volume = PositionGetDouble(POSITION_VOLUME);

      double profitPips = 0.0;
      if(pType == POSITION_TYPE_BUY)
         profitPips = (bid - openPrice) / g_tbo_pipSize;
      else
         profitPips = (openPrice - ask) / g_tbo_pipSize;

      if(profitPips >= InpTBO_PartialProfitPips)
      {
         double closeVol = NormalizeDouble(volume * InpTBO_PartialClosePercent / 100.0, 2);
         double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);

         if(closeVol >= minLot && (volume - closeVol) >= minLot)
         {
            if(tboTrade.PositionClosePartial(ticket, closeVol))
            {
               PrintFormat("PARTIAL CLOSE | Ticket=%d | Closed %.2f lot (%.0f%%) @ %.1f pips profit",
                          ticket, closeVol, InpTBO_PartialClosePercent, profitPips);

               // Record bahwa partial sudah dilakukan
               int idx = ArraySize(g_tbo_partialRecords);
               ArrayResize(g_tbo_partialRecords, idx + 1);
               g_tbo_partialRecords[idx].ticket = ticket;
               g_tbo_partialRecords[idx].done = true;
            }
         }
      }
   }
}

//+------------------------------------------------------------------+
//| Trailing Stop Management (Multi-Stage + Classic + Breakeven)    |
//+------------------------------------------------------------------+
void TBO_ManageTrailing()
{
   if(InpTBO_TrailMode == TBO_TRAIL_OFF) return;

   tboSymb.RefreshRates();
   double bid = tboSymb.Bid();
   double ask = tboSymb.Ask();
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);

   for(int i = PositionsTotal()-1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpTBO_MagicNumber) continue;

      ENUM_POSITION_TYPE pType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSL = PositionGetDouble(POSITION_SL);
      double curTP = PositionGetDouble(POSITION_TP);
      double newSL = curSL;

      switch(InpTBO_TrailMode)
      {
         case TBO_TRAIL_CLASSIC:
         {
            double actDist = InpTBO_TrailActivatePips * g_tbo_pipSize;
            double trailDist = InpTBO_TrailDistancePips * g_tbo_pipSize;

            if(pType == POSITION_TYPE_BUY)
            {
               if((bid - openPrice) >= actDist)
               {
                  double p = bid - trailDist;
                  if(p > curSL) newSL = p;
               }
            }
            else
            {
               if((openPrice - ask) >= actDist)
               {
                  double p = ask + trailDist;
                  if(curSL == 0.0 || p < curSL) newSL = p;
               }
            }
            break;
         }

         case TBO_TRAIL_BREAKEVEN:
         {
            double beTrig = InpTBO_TrailActivatePips * g_tbo_pipSize;
            double beOff = InpTBO_BEOffsetPips * g_tbo_pipSize;
            double trailDist = InpTBO_TrailDistancePips * g_tbo_pipSize;

            if(pType == POSITION_TYPE_BUY)
            {
               if(!g_tbo_beReached && (bid - openPrice) >= beTrig)
               {
                  double beSL = openPrice + beOff;
                  if(beSL > curSL)
                  {
                     newSL = beSL;
                     g_tbo_beReached = true;
                     PrintFormat("BREAKEVEN BUY | Ticket=%d | SL→%.2f", ticket, newSL);
                  }
               }
               if(g_tbo_beReached)
               {
                  double p = bid - trailDist;
                  if(p > curSL) newSL = p;
               }
            }
            else
            {
               if(!g_tbo_beReached && (openPrice - ask) >= beTrig)
               {
                  double beSL = openPrice - beOff;
                  if(curSL == 0.0 || beSL < curSL)
                  {
                     newSL = beSL;
                     g_tbo_beReached = true;
                     PrintFormat("BREAKEVEN SELL | Ticket=%d | SL→%.2f", ticket, newSL);
                  }
               }
               if(g_tbo_beReached)
               {
                  double p = ask + trailDist;
                  if(curSL == 0.0 || p < curSL) newSL = p;
               }
            }
            break;
         }

         case TBO_TRAIL_MULTI_STAGE:
         {
            // Hitung profit running dalam pips
            double profitPips = 0.0;
            if(pType == POSITION_TYPE_BUY)
               profitPips = (bid - openPrice) / g_tbo_pipSize;
            else
               profitPips = (openPrice - ask) / g_tbo_pipSize;

            // Tentukan stage yang aktif
            double activeDist = 0.0;
            double activeStep = 0.0;
            int activeStage = 0;

            if(profitPips >= InpTBO_Stage2ActivatePips)
            {
               // Stage 2: Peak zone - jarak ketat
               activeDist = InpTBO_Stage2DistancePips * g_tbo_pipSize;
               activeStep = InpTBO_Stage2StepPips * g_tbo_pipSize;
               activeStage = 2;
            }
            else if(profitPips >= InpTBO_Stage1ActivatePips)
            {
               // Stage 1: Growth zone - beri ruang napas
               activeDist = InpTBO_Stage1DistancePips * g_tbo_pipSize;
               activeStep = InpTBO_Stage1StepPips * g_tbo_pipSize;
               activeStage = 1;
            }
            else
            {
               // Profit belum cukup - IDLE
               break;
            }

            // Eksekusi modifikasi SL
            if(pType == POSITION_TYPE_BUY)
            {
               double newSLcandidate = bid - activeDist;
               if(newSLcandidate > curSL && (curSL == 0.0 || (newSLcandidate - curSL) >= activeStep))
               {
                  newSL = newSLcandidate;
                  PrintFormat("MULTI-STAGE BUY Stage%d | Ticket=%d | Profit=%.1fpips | SL %.2f→%.2f",
                             activeStage, ticket, profitPips, curSL, newSL);
               }
            }
            else // SELL
            {
               double newSLcandidate = ask + activeDist;
               if(curSL == 0.0 || (newSLcandidate < curSL && (curSL - newSLcandidate) >= activeStep))
               {
                  newSL = newSLcandidate;
                  PrintFormat("MULTI-STAGE SELL Stage%d | Ticket=%d | Profit=%.1fpips | SL %.2f→%.2f",
                             activeStage, ticket, profitPips, curSL, newSL);
               }
            }
            break;
         }

         case TBO_TRAIL_R_STAGE:
         {
            // (v3.3) Trailing 2 stage dalam kelipatan R. 1R = jarak SL awal (ATR x SLMultiplier saat entry).
            double risk = TBO_GetInitialRisk(ticket, openPrice, curSL);
            if(risk <= 0.0) break;

            double profitDist = (pType == POSITION_TYPE_BUY) ? (bid - openPrice) : (openPrice - ask);
            double profitR    = profitDist / risk;

            double rDist = 0.0;
            double rStep = 0.0;
            int    rStage = 0;

            if(profitR >= InpTBO_RStage2ActivateR)
            {
               rDist  = InpTBO_RStage2DistR * risk;
               rStep  = InpTBO_RStage2StepR * risk;
               rStage = 2;
            }
            else if(profitR >= InpTBO_RStage1ActivateR)
            {
               rDist  = InpTBO_RStage1DistR * risk;
               rStep  = InpTBO_RStage1StepR * risk;
               rStage = 1;
            }
            else
               break; // profit belum cukup - IDLE

            if(pType == POSITION_TYPE_BUY)
            {
               double cand = bid - rDist;
               if(cand > curSL && (curSL == 0.0 || (cand - curSL) >= rStep))
               {
                  newSL = cand;
                  PrintFormat("R-STAGE BUY Stage%d | Ticket=%I64u | Profit=%.2fR | SL %.2f→%.2f",
                              rStage, ticket, profitR, curSL, newSL);
               }
            }
            else
            {
               double cand = ask + rDist;
               if(curSL == 0.0 || (cand < curSL && (curSL - cand) >= rStep))
               {
                  newSL = cand;
                  PrintFormat("R-STAGE SELL Stage%d | Ticket=%I64u | Profit=%.2fR | SL %.2f→%.2f",
                              rStage, ticket, profitR, curSL, newSL);
               }
            }
            break;
         }
      }

      // Terapkan SL baru jika ada perubahan
      if(MathAbs(newSL - curSL) >= _Point)
      {
         newSL = NormalizeDouble(newSL, digits);
         long stopsLvl = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
         double minDist = stopsLvl * _Point;
         bool tooClose = false;

         if(pType == POSITION_TYPE_BUY && (bid - newSL) < minDist) tooClose = true;
         if(pType == POSITION_TYPE_SELL && (newSL - ask) < minDist) tooClose = true;

         if(!tooClose)
         {
            if(tboTrade.PositionModify(ticket, newSL, curTP))
            {
               PrintFormat("TRAILING | Mode=%s | Ticket=%d | SL %.2f→%.2f",
                          EnumToString(InpTBO_TrailMode), ticket, curSL, newSL);
            }
         }
      }
   }
}

//+------------------------------------------------------------------+
//| OnTick                                                           |
//+------------------------------------------------------------------+
void TBO_Tick()
{
   // 1. Friday close protection
   TBO_ManageFridayClose();

   // 2. Partial close management
   TBO_ManagePartialClose();

   // 3. Trailing dikelola setiap tick
   TBO_ManageTrailing();

   // 4. Entry hanya pada bar baru
   datetime barTime = iTime(_Symbol, InpTBO_TF, 0);
   if(barTime == g_tbo_lastBarTime)
      return;
   g_tbo_lastBarTime = barTime;

   tboSymb.Refresh();
   tboSymb.RefreshRates();

   // 5. Proteksi bulanan
   if(TBO_IsMonthlyStopActive())
      return;

   // 6. Filter jam
   if(!TBO_IsTimeAllowed())
      return;

   // 6b. (v2.1) Blok entry baru Jumat sore agar tidak menginap akhir pekan
   if(InpTBO_FridayCloseEnable)
   {
      MqlDateTime dtF;
      TimeToStruct(TimeCurrent(), dtF);
      if(dtF.day_of_week == 5 && dtF.hour >= InpTBO_FridayNoEntryHour)
         return;
   }

   // 7. Spread
   double spreadPips = (tboSymb.Ask() - tboSymb.Bid()) / g_tbo_pipSize;
   if(InpTBO_MaxSpreadPips > 0 && spreadPips > InpTBO_MaxSpreadPips)
      return;

   // 8. Batas posisi
   int buys = 0;
   int sells = 0;
   int total = TBO_CountMyPositions(buys, sells);
   if(total >= InpTBO_MaxPositions)
      return;

   // 9. Sinyal breakout
   bool isBuy = false;
   bool isSell = false;
   if(!TBO_CheckBreakout(isBuy, isSell))
      return;

   // 10. Arah harus searah posisi yang sudah ada
   if(InpTBO_SameDirOnly)
   {
      if(isBuy && sells > 0) return;
      if(isSell && buys > 0) return;
   }

   // 11. Filter tren HTF (strict untuk short jika enabled)
   if(isBuy)
   {
      int minReqBuy = (InpTBO_BuyMinAligned > 0) ? InpTBO_BuyMinAligned : InpTBO_HTFMinAligned;
      if(!TBO_ValidateHTFTrend(true, minReqBuy))
         return;
   }
   if(isSell)
   {
      int minReq = InpTBO_UseStrictShort ? InpTBO_ShortMinAligned : InpTBO_HTFMinAligned;
      if(!TBO_ValidateHTFTrend(false, minReq))
         return;
   }

   // 11b. (CAP) batas posisi searah lintas modul
   if(!CAP_Allowed(isBuy))
      return;

   // 12. ATR bar sinyal
   double atrBuf[];
   ArraySetAsSeries(atrBuf, true);
   if(CopyBuffer(g_tbo_atrHandle, 0, 1, 1, atrBuf) < 1)
      return;

   double atrValue   = atrBuf[0];
   double slDistance = atrValue * InpTBO_SLMultiplier;
   double tpDistance = slDistance * InpTBO_TPRiskReward;
   if(slDistance <= 0.0)
      return;

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double lot = TBO_CalcLotSize(slDistance);
   if(lot <= 0.0)
   {
      Print("TBO ditolak: lot minimum melebihi batas risiko");
      return;
   }

   // 12b. (v2.1) Guard lot tetap: tolak entry bila risiko implisit (SL penuh) melebihi batas
   if(!InpTBO_UseAutoLot)
   {
      double tvG  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      double tsG  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      double balG = AccountInfoDouble(ACCOUNT_BALANCE);
      if(tvG > 0.0 && tsG > 0.0 && balG > 0.0)
      {
         double impliedRisk = lot * (slDistance / tsG) * tvG / balG * 100.0;
         if(impliedRisk > InpTBO_MaxFixedLotRiskPct)
         {
            PrintFormat("ENTRY DITOLAK | lot tetap %.2f berisiko %.1f%% balance (batas %.1f%%). Aktifkan InpTBO_UseAutoLot atau kecilkan lot.",
                        lot, impliedRisk, InpTBO_MaxFixedLotRiskPct);
            return;
         }
      }
   }

   bool useTrail = (InpTBO_TrailMode != TBO_TRAIL_OFF);

   if(isBuy)
   {
      double entry = tboSymb.Ask();
      double sl    = NormalizeDouble(entry - slDistance, digits);
      double tp    = useTrail ? 0.0 : NormalizeDouble(entry + tpDistance, digits);

      PrintFormat(">> BUY | Entry=%.2f SL=%.2f (%.0f pips) TP=%s Lot=%.2f | Trail=%s | Posisi=%d",
                  entry, sl, slDistance / g_tbo_pipSize,
                  useTrail ? "Trailing" : StringFormat("%.2f", tp),
                  lot, EnumToString(InpTBO_TrailMode), total);

      g_tbo_beReached = false;
      if(tboTrade.Buy(lot, _Symbol, entry, sl, tp, "TBO_BUY_v2"))
      {
         if(InpTBO_EnableAlerts) Alert("Trend Breakout BUY @ ", entry);
      }
      else
      {
         PrintFormat("ORDER BUY FAILED | Code=%d | %s",
                     tboTrade.ResultRetcode(), tboTrade.ResultRetcodeDescription());
      }
   }
   else if(isSell)
   {
      double entry = tboSymb.Bid();
      double sl    = NormalizeDouble(entry + slDistance, digits);
      double tp    = useTrail ? 0.0 : NormalizeDouble(entry - tpDistance, digits);

      PrintFormat(">> SELL | Entry=%.2f SL=%.2f (%.0f pips) TP=%s Lot=%.2f | Trail=%s | Posisi=%d",
                  entry, sl, slDistance / g_tbo_pipSize,
                  useTrail ? "Trailing" : StringFormat("%.2f", tp),
                  lot, EnumToString(InpTBO_TrailMode), total);

      g_tbo_beReached = false;
      if(tboTrade.Sell(lot, _Symbol, entry, sl, tp, "TBO_SELL_v2"))
      {
         if(InpTBO_EnableAlerts) Alert("Trend Breakout SELL @ ", entry);
      }
      else
      {
         PrintFormat("ORDER SELL FAILED | Code=%d | %s",
                     tboTrade.ResultRetcode(), tboTrade.ResultRetcodeDescription());
      }
   }
}
//+------------------------------------------------------------------+

//##################################################################
//##  MODUL 2: ARB - ASIAN RANGE BREAKOUT
//##################################################################
//+------------------------------------------------------------------+
//| ENUMS                                                             |
//+------------------------------------------------------------------+
enum ENUM_ARB_TRAIL_MODE
{
   ARB_TRAIL_OFF           = 0,  // OFF - Tanpa trailing (SL/TP tetap)
   ARB_TRAIL_CLASSIC       = 1,  // CLASSIC - SL ikut harga setiap tick
   ARB_TRAIL_BREAKEVEN     = 2,  // BREAKEVEN - Geser ke BE dulu lalu trailing
   ARB_TRAIL_STEP          = 3,  // STEP - Trailing bergerak per langkah
   ARB_TRAIL_MULTI_STAGE   = 5,  // MULTI-STAGE - Akselerasi bertingkat 2 stage (pips)
   ARB_TRAIL_R_MULTI       = 6   // R-MULTI - 2 stage dalam kelipatan R (jarak SL awal)
};

//+------------------------------------------------------------------+
//| INPUT PARAMETERS                                                  |
//+------------------------------------------------------------------+
input group "=== [ARB] 1. Range Asia & Jam (WAKTU SERVER) ==="
input int    InpARB_RangeStartHour   = 0;      // Jam mulai range
input int    InpARB_RangeEndHour     = 6;      // Jam akhir range (entry dibuka setelah ini)
input int    InpARB_EntryEndHour     = 9;     // Entry hanya boleh sebelum jam ini
input int    InpARB_ExitHour         = 12;     // Tutup semua posisi pada jam ini
input double InpARB_BufferPips       = 0.0;    // Buffer di atas High / bawah Low (pips)

input group "=== [ARB] 2. Filter Lebar Range ==="
input int    InpARB_ATRPeriod        = 14;     // ATR Period (timeframe M5)
input double InpARB_MaxRangeATR      = 15.0;   // Skip hari jika range > ini x ATR (0 = off)
input double InpARB_MinRangeATR      = 0.0;    // Skip hari jika range < ini x ATR (0 = off)
input double InpARB_MinSLPips        = 50.0;   // SL minimum (pips) - skip jika lebih kecil

input group "=== [ARB] 3. Take Profit ==="
input double InpARB_TPRiskReward     = 0.0;    // TP = risiko x ini (0 = tanpa TP, keluar by trailing R-MULTI / jam keluar)

input group "=== [ARB] 4. Trend Filter (OPSIONAL) ==="
input bool   InpARB_UseTrendFilter   = true;  // Gunakan Trend Filter?
input int    InpARB_TrendMinAligned  = 2;      // Min jumlah TF yang searah sinyal (1-3)
input ENUM_TIMEFRAMES InpARB_Trend1TF = PERIOD_M15; // TF 1
input int    InpARB_Trend1Fast       = 50;     // TF 1: EMA cepat
input int    InpARB_Trend1Slow       = 200;    // TF 1: EMA lambat
input ENUM_TIMEFRAMES InpARB_Trend2TF = PERIOD_M30; // TF 2
input int    InpARB_Trend2Fast       = 50;     // TF 2: EMA cepat
input int    InpARB_Trend2Slow       = 200;    // TF 2: EMA lambat
input ENUM_TIMEFRAMES InpARB_Trend3TF = PERIOD_H1;  // TF 3
input int    InpARB_Trend3Fast       = 20;     // TF 3: EMA cepat
input int    InpARB_Trend3Slow       = 50;     // TF 3: EMA lambat

input group "=== [ARB] 5. Trailing Stop (OPSIONAL) ==="
input ENUM_ARB_TRAIL_MODE InpARB_TrailMode = ARB_TRAIL_R_MULTI;   // Mode Trailing Stop
input double InpARB_TrailDistancePips  = 2000.0;      // [CLASSIC/STEP/BREAKEVEN] Jarak trailing (pips)
input double InpARB_TrailActivatePips  = 3000.0;      // [CLASSIC/STEP] Profit minimum untuk aktif (pips)
input double InpARB_TrailStepPips      = 500.0;       // [STEP] Langkah minimum SL (pips)
input double InpARB_BETriggerPips      = 3000.0;      // [BREAKEVEN] Profit pemicu BE (pips)
input double InpARB_BEOffsetPips       = 500.0;       // [BREAKEVEN] Offset BE (pips)
// Multi-Stage (pips)
input double InpARB_Stage1ActivatePips = 5000.0;      // [MULTI] Stage 1: profit pemicu (pips)
input double InpARB_Stage1DistancePips = 4000.0;      // [MULTI] Stage 1: jarak SL (pips)
input double InpARB_Stage1StepPips     = 1000.0;      // [MULTI] Stage 1: langkah minimum SL (pips)
input double InpARB_Stage2ActivatePips = 10000.0;     // [MULTI] Stage 2: profit pemicu (pips)
input double InpARB_Stage2DistancePips = 2000.0;      // [MULTI] Stage 2: jarak SL ketat (pips)
input double InpARB_Stage2StepPips     = 500.0;       // [MULTI] Stage 2: langkah minimum SL (pips)

input group "=== [ARB] 5b. Trailing R-MULTI (kelipatan R = jarak SL awal) ==="
input double InpARB_RStage1ActivateR   = 4.0;         // [R-MULTI] Stage 1: profit pemicu (R)
input double InpARB_RStage1DistR       = 2.0;         // [R-MULTI] Stage 1: jarak SL dari harga (R)
input double InpARB_RStage1StepR       = 0.3;         // [R-MULTI] Stage 1: langkah minimum SL (R)
input double InpARB_RStage2ActivateR   = 8.0;         // [R-MULTI] Stage 2: profit pemicu (R)
input double InpARB_RStage2DistR       = 1.5;         // [R-MULTI] Stage 2: jarak SL ketat (R)
input double InpARB_RStage2StepR       = 0.25;         // [R-MULTI] Stage 2: langkah minimum SL (R)

input group "=== [ARB] 6. Lot & Risk ==="
input bool   InpARB_UseAutoLot       = true;   // Lot otomatis dari risiko %?
input double InpARB_RiskPercent      = 2.25;    // Risiko per trade (% saldo)
input double InpARB_LotSize          = 0.1;   // Lot tetap (jika auto lot OFF)
input double InpARB_MaxLot           = 5.0;    // Lot maksimum (0 = tanpa batas)

input group "=== [ARB] 7. Sistem ==="
input ulong  InpARB_MagicNumber      = 99102;  // Magic Number
input int    InpARB_Slippage         = 30;     // Slippage (points)
input int    InpARB_MaxSpreadPips    = 30;     // Spread maksimum (pips; 0 = off)
input int    InpARB_MaxTradesPerDay  = 1;      // Maks entry per hari
input bool   InpARB_EnableAlerts     = false;  // Aktifkan Alert?

input group "=== [ARB] 8. Proteksi Risiko (OPSIONAL) ==="
input bool   InpARB_UseRiskGuard     = true;  // Aktifkan proteksi risiko?
input double InpARB_DailyLossPct     = 5.0;    // Stop entry baru jika rugi harian >= % equity
input double InpARB_MonthlyDDPct     = 8.0;    // Stop entry baru jika DD bulanan >= % equity
input double InpARB_KillSwitchPct    = 25.0;   // KILL SWITCH: DD dari puncak equity (modul ARB bila GuardPerModule) >= %
input bool   InpARB_ResetKillSwitch  = false;  // Reset kill switch (true, pasang ulang EA, lalu false lagi)

input group "=== [ARB] 9. Filter Spread Adaptif (OPSIONAL) ==="
input bool   InpARB_UseSpreadMedian  = true;  // Tolak entry jika spread > median x pengali?
input double InpARB_SpreadMedianMult = 1.5;    // Pengali median spread
input int    InpARB_SpreadMedianDays = 20;     // Periode median spread (hari)

//+------------------------------------------------------------------+
//| GLOBAL VARIABLES                                                  |
//+------------------------------------------------------------------+
double   g_arb_pip          = 0.0;
int      g_arb_atrHandle    = INVALID_HANDLE;
int      g_arb_trFast[3]    = {INVALID_HANDLE, INVALID_HANDLE, INVALID_HANDLE};
int      g_arb_trSlow[3]    = {INVALID_HANDLE, INVALID_HANDLE, INVALID_HANDLE};
datetime g_arb_day          = 0;       // awal hari server saat ini
bool     g_arb_rangeReady   = false;   // range hari ini sudah dihitung
bool     g_arb_rangeValid   = false;   // range lolos filter
double   g_arb_hi           = 0.0;
double   g_arb_lo           = 0.0;
int      g_arb_tradesToday  = 0;
datetime g_arb_lastTry      = 0;

// cache trend filter (diperbarui tiap bar M5 baru)
datetime g_arb_trendBar     = 0;
bool     g_arb_trendReady   = false;
int      g_arb_trendUp      = 0;
int      g_arb_trendDn      = 0;

// log reject (dibatasi 1x per bar M5 per alasan)
datetime g_arb_lastRejBar   = 0;
string   g_arb_lastRejWhy   = "";

// state proteksi risiko
double   g_arb_peakEq       = 0.0;
double   g_arb_dayStartEq   = 0.0;
double   g_arb_monStartEq   = 0.0;
int      g_arb_dayKey       = 0;
int      g_arb_monKey       = 0;
bool     g_arb_killed       = false;

// state proteksi per modul (v2)
double   g_arb_baseEq       = 0.0;     // equity acuan awal kurva modul ARB
datetime g_arb_baseTime     = 0;       // realized dihitung sejak waktu ini
double   g_arb_realCache    = 0.0;
bool     g_arb_realDirty    = true;
int      g_arb_lastPosCnt   = -1;

// cache median spread
double   g_arb_medSpread    = 0.0;
int      g_arb_medKey       = 0;

//+------------------------------------------------------------------+
//| Helpers umum                                                      |
//+------------------------------------------------------------------+
datetime ARB_DayStart(datetime t)
{
   MqlDateTime d;
   TimeToStruct(t, d);
   return t - (d.hour * 3600 + d.min * 60 + d.sec);
}

int ARB_HourOf(datetime t)
{
   MqlDateTime d;
   TimeToStruct(t, d);
   return d.hour;
}

bool ARB_HasOpenPosition()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpARB_MagicNumber) continue;
      return true;
   }
   return false;
}

// Jumlah entry (deal IN) milik EA ini sejak awal hari server
int ARB_CountTodayEntries()
{
   int cnt = 0;
   if(!HistorySelect(g_arb_day, TimeCurrent() + 60)) return 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
   {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0) continue;
      if(HistoryDealGetInteger(tk, DEAL_MAGIC) != (long)InpARB_MagicNumber) continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol) continue;
      if(HistoryDealGetInteger(tk, DEAL_ENTRY) != DEAL_ENTRY_IN) continue;
      cnt++;
   }
   return cnt;
}

//+------------------------------------------------------------------+
//| Global variable persisten (state risiko + risiko awal posisi)     |
//+------------------------------------------------------------------+
string ARB_GVKey(const string name)
{
   return StringFormat("ARB_%I64d_%s_%I64u_%s",
                       AccountInfoInteger(ACCOUNT_LOGIN), _Symbol, InpARB_MagicNumber, name);
}
double ARB_GVGet(const string name, const double def)
{
   string k = ARB_GVKey(name);
   return GlobalVariableCheck(k) ? GlobalVariableGet(k) : def;
}
void ARB_GVSet(const string name, const double val)
{
   GlobalVariableSet(ARB_GVKey(name), val);
}
void ARB_SaveState()
{
   ARB_GVSet(InpGuardPerModule ? "mpeak" : "peak", g_arb_peakEq);
   ARB_GVSet("base",     g_arb_baseEq);
   ARB_GVSet("basetime", (double)g_arb_baseTime);
   ARB_GVSet("daykey",   (double)g_arb_dayKey);
   ARB_GVSet("daystart", g_arb_dayStartEq);
   ARB_GVSet("monkey",   (double)g_arb_monKey);
   ARB_GVSet("monstart", g_arb_monStartEq);
}

// Jumlah posisi terbuka milik ARB
int ARB_OwnPosCount()
{
   int c = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpARB_MagicNumber) continue;
      c++;
   }
   return c;
}

// Realized P/L ARB sejak baseTime (di-cache; dihitung ulang bila jumlah posisi berubah / ada entry baru)
double ARB_RealizedCached()
{
   int cnt = ARB_OwnPosCount();
   if(g_arb_realDirty || cnt != g_arb_lastPosCnt)
   {
      g_arb_realCache  = ModuleRealizedPnL(InpARB_MagicNumber, g_arb_baseTime);
      g_arb_lastPosCnt = cnt;
      g_arb_realDirty  = false;
   }
   return g_arb_realCache;
}

// Equity "virtual" modul ARB = equity awal + P/L ARB (realized + floating)
double ARB_ModuleEquity()
{
   return g_arb_baseEq + ARB_RealizedCached() + ModuleFloatingPnL(InpARB_MagicNumber);
}

//+------------------------------------------------------------------+
//| Log REJECT terstruktur (1x per bar M5 per alasan)                 |
//+------------------------------------------------------------------+
void ARB_LogReject(const string why)
{
   datetime b = iTime(_Symbol, PERIOD_M5, 0);
   if(b == g_arb_lastRejBar && why == g_arb_lastRejWhy) return;
   g_arb_lastRejBar = b;
   g_arb_lastRejWhy = why;
   PrintFormat("REJECT | %s | spread=%d pts", why, (int)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD));
}

//+------------------------------------------------------------------+
//| Lot                                                               |
//+------------------------------------------------------------------+
double ARB_NormalizeLot(double lot)
{
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(InpARB_MaxLot > 0.0) maxLot = MathMin(maxLot, InpARB_MaxLot);
   if(stepLot > 0.0) lot = MathFloor(lot / stepLot + 1e-9) * stepLot;
   lot = MathMax(minLot, MathMin(maxLot, lot));
   return NormalizeDouble(lot, 2);
}

// Hitung lot dari risiko % saldo dan jarak SL (pakai OrderCalcProfit)
double ARB_CalcLot(ENUM_ORDER_TYPE type, double entry, double sl)
{
   if(!InpARB_UseAutoLot) return ARB_NormalizeLot(InpARB_LotSize * DDT_FactorFor(DDT_MOD_ARB));

   double lossPerLot = 0.0;
   if(!OrderCalcProfit(type, _Symbol, 1.0, entry, sl, lossPerLot) || lossPerLot == 0.0)
   {
      double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      if(tickVal <= 0.0 || tickSize <= 0.0) return ARB_NormalizeLot(InpARB_LotSize);
      lossPerLot = (MathAbs(entry - sl) / tickSize) * tickVal;
   }
   lossPerLot = MathAbs(lossPerLot);
   if(lossPerLot <= 0.0) return ARB_NormalizeLot(InpARB_LotSize);

   double riskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * InpARB_RiskPercent / 100.0 * DDT_FactorFor(DDT_MOD_ARB);
   if(!RISK_MinLotOK(riskMoney, lossPerLot)) return 0.0;
   double lot = ARB_NormalizeLot(riskMoney / lossPerLot);

   // Pastikan margin cukup
   double margin = 0.0;
   if(OrderCalcMargin(type, _Symbol, lot, entry, margin) && margin > 0.0)
   {
      double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
      if(margin > freeMargin * 0.9)
      {
         lot = ARB_NormalizeLot(lot * (freeMargin * 0.9) / margin);
         PrintFormat("LOT dikurangi karena margin | lot=%.2f", lot);
      }
   }
   return lot;
}

//+------------------------------------------------------------------+
//| Filter: Trend Alignment (EMA cepat vs lambat, bar HTF tertutup)  |
//|  BUY : EMA cepat > EMA lambat | SELL: EMA cepat < EMA lambat     |
//|  Lolos jika jumlah TF yang searah >= InpARB_TrendMinAligned          |
//+------------------------------------------------------------------+
bool ARB_TrendAligned(bool isBuy)
{
   if(!InpARB_UseTrendFilter) return true;

   datetime bar = iTime(_Symbol, PERIOD_M5, 0);
   if(bar != g_arb_trendBar)
   {
      g_arb_trendBar = bar;
      int up = 0, dn = 0;
      bool ok = true;
      for(int k = 0; k < 3; k++)
      {
         double f[], s[];
         if(g_arb_trFast[k] == INVALID_HANDLE || g_arb_trSlow[k] == INVALID_HANDLE ||
            CopyBuffer(g_arb_trFast[k], 0, 1, 1, f) < 1 ||
            CopyBuffer(g_arb_trSlow[k], 0, 1, 1, s) < 1)
         {
            ok = false;
            break;
         }
         if(f[0] > s[0]) up++;
         else if(f[0] < s[0]) dn++;
      }
      g_arb_trendReady = ok;
      if(ok) { g_arb_trendUp = up; g_arb_trendDn = dn; }
   }

   if(!g_arb_trendReady) return false;   // data EMA belum siap -> tahan entry
   int aligned = isBuy ? g_arb_trendUp : g_arb_trendDn;
   return (aligned >= InpARB_TrendMinAligned);
}

//+------------------------------------------------------------------+
//| Median spread (points) M5, di-cache per hari                      |
//+------------------------------------------------------------------+
double ARB_GetMedianSpread()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int key = dt.year * 1000 + dt.day_of_year;
   if(key == g_arb_medKey && g_arb_medSpread > 0.0) return g_arb_medSpread;

   int bars = InpARB_SpreadMedianDays * 288;
   int arr[];
   int got = CopySpread(_Symbol, PERIOD_M5, 1, bars, arr);
   if(got < 100) return g_arb_medSpread;      // pakai nilai lama bila data kurang
   ArraySort(arr);
   g_arb_medSpread = (got % 2 == 1) ? (double)arr[got / 2]
                                : (arr[got / 2 - 1] + arr[got / 2]) / 2.0;
   g_arb_medKey = key;
   return g_arb_medSpread;
}

//+------------------------------------------------------------------+
//| Tutup semua posisi EA ini                                         |
//+------------------------------------------------------------------+
void ARB_CloseAllEA(const string reason)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpARB_MagicNumber) continue;
      if(!arbTrade.PositionClose(ticket))
         PrintFormat("CLOSE FAILED | #%I64u | %s | %d", ticket, reason, arbTrade.ResultRetcode());
   }
}

//+------------------------------------------------------------------+
//| Update state proteksi risiko (dipanggil tiap tick, murah)         |
//+------------------------------------------------------------------+
void ARB_UpdateRiskState()
{
   if(!InpARB_UseRiskGuard) return;

   double eq = CMB_Equity();
   double ke = InpGuardPerModule ? ARB_ModuleEquity() : eq;   // equity acuan kill switch
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int dayKey = dt.year * 1000 + dt.day_of_year;
   int monKey = dt.year * 100 + dt.mon;

   if(dayKey != g_arb_dayKey) { g_arb_dayKey = dayKey; g_arb_dayStartEq = eq; }
   if(monKey != g_arb_monKey) { g_arb_monKey = monKey; g_arb_monStartEq = eq; }
   if(ke > g_arb_peakEq) g_arb_peakEq = ke;

   if(!g_arb_killed && g_arb_peakEq > 0.0)
   {
      double dd = (g_arb_peakEq - ke) / g_arb_peakEq * 100.0;
      if(dd >= InpARB_KillSwitchPct)
      {
         g_arb_killed = true;
         ARB_GVSet("kill", 1.0);
         ARB_SaveState();
         PrintFormat("!!! KILL SWITCH !!! DD %.2f%% dari puncak (%.2f -> %.2f). Posisi EA ditutup.",
                     dd, g_arb_peakEq, ke);
         ARB_CloseAllEA("kill switch");
         Alert("EA Asian Range Breakout: KILL SWITCH aktif (DD ", DoubleToString(dd, 2),
               "%). Reset manual diperlukan.");
      }
   }
}

//+------------------------------------------------------------------+
//| Cek semua filter entry. Return false + alasan jika ditolak        |
//+------------------------------------------------------------------+
bool ARB_EntryAllowed(const double ask, const double bid, string &why)
{
   if(NEWS_IsBlocked(TimeCurrent())) { why = "filter berita"; return false; }   // v3.7
   if(InpARB_UseRiskGuard)
   {
      if(g_arb_killed) { why = "kill switch aktif"; return false; }

      double eq = CMB_Equity();
      double dayDelta = eq - g_arb_dayStartEq;     // v1: seluruh akun
      double monDelta = eq - g_arb_monStartEq;
      if(InpGuardPerModule)                         // v2: P/L modul ARB saja
      {
         double fl = ModuleFloatingPnL(InpARB_MagicNumber);
         dayDelta = ModuleRealizedPnL(InpARB_MagicNumber, g_arb_day) + fl;
         monDelta = ModuleRealizedPnL(InpARB_MagicNumber, ModuleMonthStart(TimeCurrent())) + fl;
      }
      if(g_arb_dayStartEq > 0.0)
      {
         double dayPct = dayDelta / g_arb_dayStartEq * 100.0;
         if(dayPct <= -InpARB_DailyLossPct)
         { why = StringFormat("batas rugi harian (%.2f%%)", dayPct); return false; }
      }
      if(g_arb_monStartEq > 0.0)
      {
         double monPct = monDelta / g_arb_monStartEq * 100.0;
         if(monPct <= -InpARB_MonthlyDDPct)
         { why = StringFormat("batas DD bulanan (%.2f%%)", monPct); return false; }
      }
   }

   // Spread tetap (pips)
   if(InpARB_MaxSpreadPips > 0)
   {
      double sprPips = (ask - bid) / g_arb_pip;
      if(sprPips > InpARB_MaxSpreadPips)
      { why = StringFormat("spread %.1f pips > maks %d pips", sprPips, InpARB_MaxSpreadPips); return false; }
   }

   // Spread adaptif (median)
   if(InpARB_UseSpreadMedian)
   {
      long spr = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
      double med = ARB_GetMedianSpread();
      if(med > 0.0 && spr > InpARB_SpreadMedianMult * med)
      { why = StringFormat("spread %d > %.1fx median %.0f", (int)spr, InpARB_SpreadMedianMult, med); return false; }
   }
   return true;
}

//+------------------------------------------------------------------+
//| Hitung range Asia hari ini. Return false jika data belum siap.   |
//+------------------------------------------------------------------+
bool ARB_ComputeRange()
{
   datetime t0 = g_arb_day + InpARB_RangeStartHour * 3600;
   datetime t1 = g_arb_day + InpARB_RangeEndHour * 3600;

   MqlRates rates[];
   int cnt = CopyRates(_Symbol, PERIOD_M5, t0, t1 - 1, rates);
   int expected = (InpARB_RangeEndHour - InpARB_RangeStartHour) * 12;
   if(cnt < (int)(expected * 0.66))
      return false;   // data kurang (hari libur / data belum siap)

   double hi = rates[0].high;
   double lo = rates[0].low;
   for(int i = 1; i < cnt; i++)
   {
      if(rates[i].high > hi) hi = rates[i].high;
      if(rates[i].low  < lo) lo = rates[i].low;
   }

   g_arb_hi = hi;
   g_arb_lo = lo;
   double width = hi - lo;

   g_arb_rangeValid = true;
   if(width <= 0.0) g_arb_rangeValid = false;

   // ATR M5 pada bar terakhir di dalam range
   if(g_arb_rangeValid && (InpARB_MaxRangeATR > 0.0 || InpARB_MinRangeATR > 0.0))
   {
      int shift = iBarShift(_Symbol, PERIOD_M5, t1 - 1, false);
      double atrBuf[];
      if(shift < 0 || g_arb_atrHandle == INVALID_HANDLE ||
         CopyBuffer(g_arb_atrHandle, 0, shift, 1, atrBuf) < 1)
         return false;   // ATR belum siap, coba lagi
      double atr = atrBuf[0];
      if(atr > 0.0)
      {
         if(InpARB_MaxRangeATR > 0.0 && width > InpARB_MaxRangeATR * atr) g_arb_rangeValid = false;
         if(InpARB_MinRangeATR > 0.0 && width < InpARB_MinRangeATR * atr) g_arb_rangeValid = false;
      }
   }

   PrintFormat("RANGE %s | High=%.3f Low=%.3f Lebar=%.2f | %s",
               TimeToString(g_arb_day, TIME_DATE), g_arb_hi, g_arb_lo, width,
               g_arb_rangeValid ? "VALID" : "DILEWATI (filter)");
   return true;
}

//+------------------------------------------------------------------+
//| Tutup posisi pada jam keluar / posisi dari hari sebelumnya       |
//+------------------------------------------------------------------+
void ARB_ManageTimeExit(int hourNow)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpARB_MagicNumber) continue;

      datetime openTime = (datetime)PositionGetInteger(POSITION_TIME);
      bool oldDay = (ARB_DayStart(openTime) < g_arb_day);
      if(hourNow >= InpARB_ExitHour || oldDay)
      {
         if(arbTrade.PositionClose(ticket))
            PrintFormat("TIME EXIT | #%I64u ditutup pada jam %d", ticket, hourNow);
      }
   }
}

//+------------------------------------------------------------------+
//| Trailing Stop (CLASSIC / BREAKEVEN / STEP / MULTI-STAGE / R-MULTI)|
//+------------------------------------------------------------------+
void ARB_ManageTrailing()
{
   if(InpARB_TrailMode == ARB_TRAIL_OFF) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid <= 0.0 || ask <= 0.0) return;
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double minDist = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpARB_MagicNumber) continue;

      bool   isBuy  = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double open   = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSL  = PositionGetDouble(POSITION_SL);
      double curTP  = PositionGetDouble(POSITION_TP);
      double newSL  = curSL;
      double profit = isBuy ? (bid - open) : (open - ask);

      switch(InpARB_TrailMode)
      {
         case ARB_TRAIL_CLASSIC:
         {
            if(profit >= InpARB_TrailActivatePips * g_arb_pip)
            {
               double dist = InpARB_TrailDistancePips * g_arb_pip;
               if(isBuy)
               {
                  double p = bid - dist;
                  if(p > curSL) newSL = p;
               }
               else
               {
                  double p = ask + dist;
                  if(curSL == 0.0 || p < curSL) newSL = p;
               }
            }
            break;
         }

         case ARB_TRAIL_BREAKEVEN:
         {
            // BE dianggap sudah tercapai jika SL sudah di/di atas harga entry
            bool beDone = isBuy ? (curSL >= open) : (curSL > 0.0 && curSL <= open);
            if(!beDone && profit >= InpARB_BETriggerPips * g_arb_pip)
            {
               double off = InpARB_BEOffsetPips * g_arb_pip;
               if(isBuy)
               {
                  double b = open + off;
                  if(b > curSL) { newSL = b; beDone = true; }
               }
               else
               {
                  double b = open - off;
                  if(curSL == 0.0 || b < curSL) { newSL = b; beDone = true; }
               }
            }
            if(beDone && InpARB_TrailDistancePips > 0.0)
            {
               double dist = InpARB_TrailDistancePips * g_arb_pip;
               if(isBuy)
               {
                  double p = bid - dist;
                  if(p > newSL) newSL = p;
               }
               else
               {
                  double p = ask + dist;
                  if(newSL == 0.0 || p < newSL) newSL = p;
               }
            }
            break;
         }

         case ARB_TRAIL_STEP:
         {
            if(profit >= InpARB_TrailActivatePips * g_arb_pip)
            {
               double dist = InpARB_TrailDistancePips * g_arb_pip;
               double step = InpARB_TrailStepPips * g_arb_pip;
               if(isBuy)
               {
                  double p = bid - dist;
                  if(p > curSL && (p - curSL) >= step) newSL = p;
               }
               else
               {
                  double p = ask + dist;
                  if(curSL == 0.0 || (p < curSL && (curSL - p) >= step)) newSL = p;
               }
            }
            break;
         }

         case ARB_TRAIL_MULTI_STAGE:
         {
            double profitPips = profit / g_arb_pip;
            double activeDist = 0.0;
            double activeStep = 0.0;

            if(profitPips >= InpARB_Stage2ActivatePips)
            {
               activeDist = InpARB_Stage2DistancePips * g_arb_pip;
               activeStep = InpARB_Stage2StepPips * g_arb_pip;
            }
            else if(profitPips >= InpARB_Stage1ActivatePips)
            {
               activeDist = InpARB_Stage1DistancePips * g_arb_pip;
               activeStep = InpARB_Stage1StepPips * g_arb_pip;
            }
            else
               break;

            if(isBuy)
            {
               double p = bid - activeDist;
               if(p > curSL && (curSL == 0.0 || (p - curSL) >= activeStep))
                  newSL = p;
            }
            else
            {
               double p = ask + activeDist;
               if(curSL == 0.0 || (p < curSL && (curSL - p) >= activeStep))
                  newSL = p;
            }
            break;
         }

         case ARB_TRAIL_R_MULTI:
         {
            // R = jarak SL awal (disimpan saat entry). Tanpa R valid -> lewati.
            double R = ARB_GVGet("risk", 0.0);
            if(R <= 0.0) break;

            double profitR    = profit / R;
            double activeDist = 0.0;
            double activeStep = 0.0;

            if(profitR >= InpARB_RStage2ActivateR)
            {
               activeDist = InpARB_RStage2DistR * R;
               activeStep = InpARB_RStage2StepR * R;
            }
            else if(profitR >= InpARB_RStage1ActivateR)
            {
               activeDist = InpARB_RStage1DistR * R;
               activeStep = InpARB_RStage1StepR * R;
            }
            else
               break;

            if(isBuy)
            {
               double p = bid - activeDist;
               if(p > curSL && (curSL == 0.0 || (p - curSL) >= activeStep))
                  newSL = p;
            }
            else
            {
               double p = ask + activeDist;
               if(curSL == 0.0 || (p < curSL && (curSL - p) >= activeStep))
                  newSL = p;
            }
            break;
         }

         default:
            break;
      }

      // Terapkan SL baru (SL hanya maju)
      if(MathAbs(newSL - curSL) >= _Point)
      {
         newSL = NormalizeDouble(newSL, digits);
         bool tooClose = isBuy ? ((bid - newSL) < minDist) : ((newSL - ask) < minDist);
         if(!tooClose)
         {
            if(arbTrade.PositionModify(ticket, newSL, curTP))
               PrintFormat("TRAIL | #%I64u | %s | SL %.3f -> %.3f",
                           ticket, EnumToString(InpARB_TrailMode), curSL, newSL);
         }
      }
   }
}

//+------------------------------------------------------------------+
//| OnInit                                                            |
//+------------------------------------------------------------------+
int ARB_Init()
{
   if(InpARB_RangeStartHour < 0 || InpARB_RangeStartHour >= InpARB_RangeEndHour ||
      InpARB_RangeEndHour > InpARB_EntryEndHour || InpARB_EntryEndHour > InpARB_ExitHour ||
      InpARB_ExitHour > 24)
   {
      Print("ERROR: urutan jam harus Start < RangeEnd <= EntryEnd <= Exit <= 24");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpARB_UseTrendFilter && (InpARB_TrendMinAligned < 1 || InpARB_TrendMinAligned > 3))
   {
      Print("ERROR: InpARB_TrendMinAligned harus 1-3");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpARB_TrailMode == ARB_TRAIL_MULTI_STAGE && InpARB_Stage2ActivatePips <= InpARB_Stage1ActivatePips)
   {
      Print("ERROR: InpARB_Stage2ActivatePips harus lebih besar dari InpARB_Stage1ActivatePips");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpARB_TrailMode == ARB_TRAIL_R_MULTI && InpARB_RStage2ActivateR <= InpARB_RStage1ActivateR)
   {
      Print("ERROR: InpARB_RStage2ActivateR harus lebih besar dari InpARB_RStage1ActivateR");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpARB_UseRiskGuard && (InpARB_DailyLossPct <= 0.0 || InpARB_MonthlyDDPct <= 0.0 || InpARB_KillSwitchPct <= 0.0))
   {
      Print("ERROR: batas proteksi risiko harus > 0");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpARB_UseSpreadMedian && (InpARB_SpreadMedianMult <= 0.0 || InpARB_SpreadMedianDays < 1))
   {
      Print("ERROR: parameter filter spread median tidak valid");
      return INIT_PARAMETERS_INCORRECT;
   }

   arbTrade.SetExpertMagicNumber(InpARB_MagicNumber);
   arbTrade.SetDeviationInPoints(InpARB_Slippage);

   uint filling = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((filling & SYMBOL_FILLING_IOC) != 0)
      arbTrade.SetTypeFilling(ORDER_FILLING_IOC);
   else if((filling & SYMBOL_FILLING_FOK) != 0)
      arbTrade.SetTypeFilling(ORDER_FILLING_FOK);
   else
      arbTrade.SetTypeFilling(ORDER_FILLING_RETURN);

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   g_arb_pip = (digits == 2 || digits == 3 || digits == 5) ? _Point * 10.0 : _Point;
   if(g_arb_pip <= 0.0) g_arb_pip = _Point;

   g_arb_atrHandle = iATR(_Symbol, PERIOD_M5, InpARB_ATRPeriod);
   if(g_arb_atrHandle == INVALID_HANDLE)
   {
      Print("ERROR: gagal membuat handle ATR");
      return INIT_FAILED;
   }

   if(InpARB_UseTrendFilter)
   {
      ENUM_TIMEFRAMES tf[3];
      int fa[3];
      int sl[3];
      tf[0] = InpARB_Trend1TF; fa[0] = InpARB_Trend1Fast; sl[0] = InpARB_Trend1Slow;
      tf[1] = InpARB_Trend2TF; fa[1] = InpARB_Trend2Fast; sl[1] = InpARB_Trend2Slow;
      tf[2] = InpARB_Trend3TF; fa[2] = InpARB_Trend3Fast; sl[2] = InpARB_Trend3Slow;
      for(int k = 0; k < 3; k++)
      {
         g_arb_trFast[k] = iMA(_Symbol, tf[k], fa[k], 0, MODE_EMA, PRICE_CLOSE);
         g_arb_trSlow[k] = iMA(_Symbol, tf[k], sl[k], 0, MODE_EMA, PRICE_CLOSE);
         if(g_arb_trFast[k] == INVALID_HANDLE || g_arb_trSlow[k] == INVALID_HANDLE)
         {
            PrintFormat("ERROR: gagal membuat handle EMA untuk TF #%d", k + 1);
            return INIT_FAILED;
         }
      }
   }

   // State persisten: bersihkan di tester agar tiap backtest mulai bersih
   if(MQLInfoInteger(MQL_TESTER))
      GlobalVariablesDeleteAll("ARB_");

   double eq = CMB_Equity();
   datetime nowT = TimeCurrent();
   if(InpARB_ResetKillSwitch)
   {
      ARB_GVSet("kill", 0.0);
      ARB_GVSet("peak", eq);
      ARB_GVSet("mpeak", eq);
      ARB_GVSet("base", eq);
      ARB_GVSet("basetime", (double)nowT);
      Print("KILL SWITCH di-reset manual. Peak equity = ", DoubleToString(eq, 2),
            " (kembalikan InpARB_ResetKillSwitch ke false)");
   }
   g_arb_killed     = (ARB_GVGet("kill", 0.0) > 0.0);
   g_arb_baseEq     = ARB_GVGet("base", eq);
   g_arb_baseTime   = (datetime)(long)ARB_GVGet("basetime", (double)nowT);
   g_arb_realDirty  = true;
   g_arb_lastPosCnt = -1;
   if(InpGuardPerModule)
      g_arb_peakEq  = MathMax(ARB_GVGet("mpeak", g_arb_baseEq), ARB_ModuleEquity());
   else
      g_arb_peakEq  = MathMax(ARB_GVGet("peak", eq), eq);
   g_arb_dayKey     = (int)ARB_GVGet("daykey", 0);
   g_arb_dayStartEq = ARB_GVGet("daystart", eq);
   g_arb_monKey     = (int)ARB_GVGet("monkey", 0);
   g_arb_monStartEq = ARB_GVGet("monstart", eq);
   if(InpARB_UseRiskGuard && g_arb_killed)
      Print("PERINGATAN: Kill switch AKTIF dari sesi sebelumnya. EA tidak akan membuka posisi. ",
            "Reset manual dengan InpARB_ResetKillSwitch=true.");

   PrintFormat("EA Asian Range Breakout v2.0 | %s | Range %02d-%02d | Entry s/d %02d | Exit %02d | MaxRange=%.1fxATR | TP=%.1fR | Risk=%.1f%% | Magic=%I64u",
               _Symbol, InpARB_RangeStartHour, InpARB_RangeEndHour, InpARB_EntryEndHour, InpARB_ExitHour,
               InpARB_MaxRangeATR, InpARB_TPRiskReward, InpARB_RiskPercent, InpARB_MagicNumber);
   PrintFormat("Trend Filter=%s (min %d/3) | Trailing=%s | RiskGuard=%s | SpreadMedian=%s",
               InpARB_UseTrendFilter ? "ON" : "OFF", InpARB_TrendMinAligned,
               EnumToString(InpARB_TrailMode),
               InpARB_UseRiskGuard ? "ON" : "OFF",
               InpARB_UseSpreadMedian ? "ON" : "OFF");
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| OnDeinit                                                          |
//+------------------------------------------------------------------+
void ARB_Deinit()
{
   ARB_SaveState();
   if(g_arb_atrHandle != INVALID_HANDLE)
      IndicatorRelease(g_arb_atrHandle);
   for(int k = 0; k < 3; k++)
   {
      if(g_arb_trFast[k] != INVALID_HANDLE) IndicatorRelease(g_arb_trFast[k]);
      if(g_arb_trSlow[k] != INVALID_HANDLE) IndicatorRelease(g_arb_trSlow[k]);
   }
}

//+------------------------------------------------------------------+
//| OnTick                                                            |
//+------------------------------------------------------------------+
void ARB_Tick()
{
   datetime now     = TimeCurrent();
   int      hourNow = ARB_HourOf(now);

   // Hari baru -> reset state
   datetime today = ARB_DayStart(now);
   if(today != g_arb_day)
   {
      g_arb_day         = today;
      g_arb_rangeReady  = false;
      g_arb_rangeValid  = false;
      g_arb_tradesToday = ARB_CountTodayEntries();
      g_arb_lastTry     = 0;
      if(InpARB_UseRiskGuard) ARB_SaveState();
   }

   // Proteksi risiko
   ARB_UpdateRiskState();
   if(InpARB_UseRiskGuard && g_arb_killed)
   {
      if(ARB_HasOpenPosition()) ARB_CloseAllEA("kill switch aktif");
      return;
   }

   // Manajemen posisi berjalan
   ARB_ManageTrailing();
   ARB_ManageTimeExit(hourNow);

   // --- Syarat entry ---
   if(hourNow < InpARB_RangeEndHour) return;              // range masih terbentuk
   if(hourNow >= InpARB_EntryEndHour) return;             // window entry selesai
   if(g_arb_tradesToday >= InpARB_MaxTradesPerDay) return;
   if(ARB_HasOpenPosition()) return;

   // Hitung range sekali (retry tiap 30 detik jika data belum siap)
   if(!g_arb_rangeReady)
   {
      if(now - g_arb_lastTry < 30) return;
      g_arb_lastTry = now;
      if(!ARB_ComputeRange()) return;
      g_arb_rangeReady = true;
   }
   if(!g_arb_rangeValid) return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(ask <= 0.0 || bid <= 0.0) return;

   int    digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double buf    = InpARB_BufferPips * g_arb_pip;
   double minSL  = InpARB_MinSLPips * g_arb_pip;
   string why    = "";

   // ---------------- BUY: tembus High ----------------
   if(ask >= g_arb_hi + buf)
   {
      if(!ARB_TrendAligned(true))
      {
         ARB_LogReject("BUY breakout tidak searah trend HTF");
         return;
      }
      if(!ARB_EntryAllowed(ask, bid, why))
      {
         ARB_LogReject("BUY ditolak: " + why);
         return;
      }

      if(!CAP_Allowed(true))
      {
         ARB_LogReject("BUY ditolak: batas posisi searah (CAP)");
         return;
      }

      double entry = ask;
      double sl    = NormalizeDouble(g_arb_lo - buf, digits);
      double risk  = entry - sl;
      if(risk < minSL)
      {
         ARB_LogReject(StringFormat("BUY: SL %.1f pips < MinSL %.1f pips", risk / g_arb_pip, InpARB_MinSLPips));
         return;
      }
      double tp = (InpARB_TPRiskReward > 0.0) ? NormalizeDouble(entry + InpARB_TPRiskReward * risk, digits) : 0.0;
      if(!CHASE_OK(ask, g_arb_hi + buf, g_arb_hi - g_arb_lo, true))
      {
         ARB_LogReject("BUY: harga sudah terlalu jauh dari level breakout");
         return;
      }
      double lot = ARB_CalcLot(ORDER_TYPE_BUY, entry, sl);
      if(lot <= 0.0)
      {
         ARB_LogReject("BUY: lot minimum melebihi batas risiko");
         return;
      }

      PrintFormat(">> BUY BREAKOUT | Entry=%.3f SL=%.3f (%.1f pips) TP=%.3f Lot=%.2f", entry, sl, risk / g_arb_pip, tp, lot);
      if(arbTrade.Buy(lot, _Symbol, 0.0, sl, tp, "AsiaBO_BUY"))
      {
         g_arb_tradesToday++;
         ARB_GVSet("risk", risk);   // R awal untuk trailing R-MULTI
         g_arb_realDirty = true;
         if(InpARB_EnableAlerts) Alert("Asian Breakout BUY @ ", entry);
      }
      else
         PrintFormat("ORDER BUY GAGAL | Code=%d | %s", arbTrade.ResultRetcode(), arbTrade.ResultRetcodeDescription());
      return;
   }

   // ---------------- SELL: tembus Low ----------------
   if(bid <= g_arb_lo - buf)
   {
      if(!ARB_TrendAligned(false))
      {
         ARB_LogReject("SELL breakout tidak searah trend HTF");
         return;
      }
      if(!ARB_EntryAllowed(ask, bid, why))
      {
         ARB_LogReject("SELL ditolak: " + why);
         return;
      }

      if(!CAP_Allowed(false))
      {
         ARB_LogReject("SELL ditolak: batas posisi searah (CAP)");
         return;
      }

      double entry = bid;
      double sl    = NormalizeDouble(g_arb_hi + buf, digits);
      double risk  = sl - entry;
      if(risk < minSL)
      {
         ARB_LogReject(StringFormat("SELL: SL %.1f pips < MinSL %.1f pips", risk / g_arb_pip, InpARB_MinSLPips));
         return;
      }
      double tp = 0.0;
      if(InpARB_TPRiskReward > 0.0)
      {
         tp = NormalizeDouble(entry - InpARB_TPRiskReward * risk, digits);
         if(tp <= 0.0) tp = 0.0;
      }
      if(!CHASE_OK(bid, g_arb_lo - buf, g_arb_hi - g_arb_lo, false))
      {
         ARB_LogReject("SELL: harga sudah terlalu jauh dari level breakout");
         return;
      }
      double lot = ARB_CalcLot(ORDER_TYPE_SELL, entry, sl);
      if(lot <= 0.0)
      {
         ARB_LogReject("SELL: lot minimum melebihi batas risiko");
         return;
      }

      PrintFormat(">> SELL BREAKOUT | Entry=%.3f SL=%.3f (%.1f pips) TP=%.3f Lot=%.2f", entry, sl, risk / g_arb_pip, tp, lot);
      if(arbTrade.Sell(lot, _Symbol, 0.0, sl, tp, "AsiaBO_SELL"))
      {
         g_arb_tradesToday++;
         ARB_GVSet("risk", risk);   // R awal untuk trailing R-MULTI
         g_arb_realDirty = true;
         if(InpARB_EnableAlerts) Alert("Asian Breakout SELL @ ", entry);
      }
      else
         PrintFormat("ORDER SELL GAGAL | Code=%d | %s", arbTrade.ResultRetcode(), arbTrade.ResultRetcodeDescription());
      return;
   }
}
//+------------------------------------------------------------------+

//##################################################################
//##  MODUL 2b: ASB - ASIAN SESSION BREAKOUT (TRANCHE TP FIX 2R)   ##
//##  Modul tambahan v3.4. Independen dari ARB (magic sendiri).    ##
//##  Logika: breakout range Asia 00-06, entry 06-15, SL = lebar   ##
//##  range, TP FIX 2R (tanpa trailing), maks 2 entry/hari.        ##
//##  Diuji pada XAUUSDc M5 Jan-Okt 2026: +33,6R, 9/10 bulan plus. ##
//##################################################################
//+------------------------------------------------------------------+
//| v3.6: TRAILING BERBASIS R untuk ASB dan GMP                      |
//|  RTRAIL_OFF        = perilaku lama (v3.51)                       |
//|  RTRAIL_R_CLASSIC  = 1 tahap: aktif di Stage1ActivateR           |
//|  RTRAIL_R_MULTI    = 2 tahap (Stage1 lalu Stage2)                |
//|  RTRAIL_R_BE_TRAIL = geser ke BE di BETrigR, lalu trailing       |
//|                      Stage1 (hanya ASB; di GMP dianggap CLASSIC) |
//|  R = jarak SL awal. Disimpan per posisi (GlobalVariable);        |
//|  bila tidak ada, diturunkan dari TP (jika TP > 0).               |
//+------------------------------------------------------------------+
enum ENUM_RTRAIL_MODE
{
   RTRAIL_OFF        = 0,  // OFF (perilaku v3.51)
   RTRAIL_R_CLASSIC  = 1,  // R-CLASSIC (1 tahap)
   RTRAIL_R_MULTI    = 2,  // R-MULTI (2 tahap)
   RTRAIL_R_BE_TRAIL = 3   // R-BE + TRAIL (BE lalu trailing)
};

string TRL_Key(const string pfx, const long pid)
{
   return StringFormat("%s_%I64d_%I64d", pfx, AccountInfoInteger(ACCOUNT_LOGIN), pid);
}
void TRL_SetR(const string pfx, const long pid, const double R)
{
   if(pid > 0 && R > 0.0) GlobalVariableSet(TRL_Key(pfx, pid), R);
}
double TRL_GetR(const string pfx, const long pid, const double open, const double tp, const double tpMult)
{
   string k = TRL_Key(pfx, pid);
   if(GlobalVariableCheck(k)) return GlobalVariableGet(k);
   if(tp > 0.0 && tpMult > 0.0) return MathAbs(tp - open) / tpMult;
   return 0.0;
}
long TRL_PosIdFromResult(CTrade &t)
{
   ulong dl  = t.ResultDeal();
   long  pid = 0;
   if(dl > 0 && HistoryDealSelect(dl)) pid = HistoryDealGetInteger(dl, DEAL_POSITION_ID);
   if(pid <= 0) pid = (long)t.ResultOrder();
   return pid;
}
// Hitung SL baru (hanya maju). profit = jarak harga berjalan dari open (>0 = untung)
double TRL_NewSL(const bool isBuy, const double open, const double curSL, const double R, const double profit,
                 const double bid, const double ask, const int mode,
                 const double a1, const double d1, const double s1,
                 const double a2, const double d2, const double s2,
                 const double beTrigR, const double beOffR)
{
   if(R <= 0.0) return curSL;
   double newSL = curSL;
   double pR    = profit / R;

   if(mode == RTRAIL_R_BE_TRAIL && pR >= beTrigR)
   {
      if(isBuy)
      {
         double be = open + beOffR * R;
         if(be > newSL) newSL = be;
      }
      else
      {
         double be = open - beOffR * R;
         if(newSL <= 0.0 || be < newSL) newSL = be;
      }
   }

   double dist = 0.0, step = 0.0;
   if(mode == RTRAIL_R_MULTI && pR >= a2)      { dist = d2 * R; step = s2 * R; }
   else if(pR >= a1)                           { dist = d1 * R; step = s1 * R; }

   if(dist > 0.0)
   {
      if(isBuy)
      {
         double p = bid - dist;
         if(p > newSL && (newSL <= 0.0 || (p - newSL) >= step)) newSL = p;
      }
      else
      {
         double p = ask + dist;
         if(newSL <= 0.0 || (p < newSL && (newSL - p) >= step)) newSL = p;
      }
   }
   return newSL;
}

input group "=== [ASB] 1. Range & Jam (WAKTU SERVER) ==="
input bool   InpASB_Enable          = true;   // Aktifkan modul ASB (tranche profit tetap)
input int    InpASB_RangeStartHour  = 0;      // Jam mulai range Asia
input int    InpASB_RangeEndHour    = 6;      // Jam akhir range (entry dibuka setelah ini)
input int    InpASB_EntryEndHour    = 15;     // Entry hanya sebelum jam ini (v3.4: diperpanjang)
input int    InpASB_ExitHour        = 16;     // Tutup semua posisi pada jam ini
input int    InpASB_MaxTradesPerDay = 2;      // Maks entry per hari
input int    InpASB_MaxConcurrent   = 1;      // Maks posisi ASB terbuka bersamaan (v3.51)
input int    InpASB_ReentryDelaySec = 300;    // Jeda minimum antar entry (detik)
input double InpASB_BufferPips      = 0.0;    // Buffer di atas High / bawah Low (pips)
input group "=== [ASB] 2. Filter Lebar Range ==="
input int    InpASB_ATRPeriod       = 14;     // ATR Period (timeframe M5)
input double InpASB_MaxRangeATR     = 15.0;   // Skip hari jika range > ini x ATR (0 = off)
input double InpASB_MinRangeATR     = 0.0;    // Skip hari jika range < ini x ATR (0 = off)
input double InpASB_MinSLPips       = 50.0;   // SL minimum (pips) - skip jika lebih kecil
input group "=== [ASB] 3. Exit ==="
input double InpASB_TP_R            = 4.0;    // TP = risiko x ini (R). 0 = tanpa TP
input group "=== [ASB] 3b. Trailing R (v3.6) ==="
input ENUM_RTRAIL_MODE InpASB_TrailMode = RTRAIL_OFF; // Mode trailing ASB (OFF = perilaku v3.51)
input double InpASB_BETrigR         = 1.0;    // [BE_TRAIL] Profit (R) untuk geser SL ke BE
input double InpASB_BEOffR          = 0.05;   // [BE_TRAIL] SL = entry + R x ini
input double InpASB_RStage1ActivateR = 1.5;   // Tahap 1: aktif saat profit >= x R
input double InpASB_RStage1DistR    = 1.0;    // Tahap 1: jarak SL dari harga (x R)
input double InpASB_RStage1StepR    = 0.1;    // Tahap 1: langkah minimum SL (x R)
input double InpASB_RStage2ActivateR = 3.0;   // Tahap 2 (R-MULTI): aktif saat profit >= x R
input double InpASB_RStage2DistR    = 0.6;    // Tahap 2: jarak SL (x R)
input double InpASB_RStage2StepR    = 0.1;    // Tahap 2: langkah minimum SL (x R)
input group "=== [ASB] 4. Lot & Risk ==="
input bool   InpASB_UseAutoLot      = true;   // Lot otomatis dari risiko %?
input double InpASB_RiskPercent     = 0.75;    // Risiko per trade (% saldo)
input double InpASB_LotSize         = 0.1;    // Lot tetap (jika auto lot OFF)
input double InpASB_MaxLot          = 5.0;    // Lot maksimum (0 = tanpa batas)
input group "=== [ASB] 5. Proteksi & Sistem ==="
input double InpASB_MonthlyLossPct  = 6.0;    // Stop entry jika rugi bulanan modul >= % saldo (0 = off)
input int    InpASB_MaxSpreadPips   = 30;     // Spread maksimum (pips; 0 = off)
input int    InpASB_FridayNoEntryHour = 18;   // Jumat: stop entry baru mulai jam ini (-1 = off)
input int    InpASB_FridayCloseHour   = 20;   // Jumat: tutup posisi mulai jam ini (-1 = off)
input ulong  InpASB_MagicNumber     = 99301;  // Magic Number
input int    InpASB_Slippage        = 30;     // Slippage (points)
input bool   InpASB_EnableAlerts    = false;  // Alert saat entry?

CTrade   asbTrade;
double   g_asb_pip          = 0.0;
datetime g_asb_day          = 0;
bool     g_asb_rangeReady   = false;
bool     g_asb_rangeValid   = false;
double   g_asb_hi           = 0.0;
double   g_asb_lo           = 0.0;
datetime g_asb_lastTry      = 0;
datetime g_asb_lastEntry    = 0;
int      g_asb_tradesToday  = 0;
int      g_asb_atrHandle    = INVALID_HANDLE;
bool     g_asb_buyArmed     = true;   // v3.51: siap entry BUY pada breakout baru
bool     g_asb_sellArmed    = true;   // v3.51: siap entry SELL pada breakout baru

datetime ASB_DayStart(const datetime t)
{
   MqlDateTime d;
   TimeToStruct(t, d);
   d.hour = 0; d.min = 0; d.sec = 0;
   return StructToTime(d);
}

int ASB_HourOf(const datetime t)
{
   MqlDateTime d;
   TimeToStruct(t, d);
   return d.hour;
}

bool ASB_IsFriday(const datetime t)
{
   MqlDateTime d;
   TimeToStruct(t, d);
   return (d.day_of_week == 5);
}

int ASB_OpenCount()
{
   int c = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpASB_MagicNumber) continue;
      c++;
   }
   return c;
}

int ASB_CountTodayEntries()
{
   datetime ds = ASB_DayStart(TimeCurrent());
   if(!HistorySelect(ds, TimeCurrent() + 60)) return 0;
   int c = 0;
   int total = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0) continue;
      if((ulong)HistoryDealGetInteger(tk, DEAL_MAGIC) != InpASB_MagicNumber) continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol) continue;
      if(HistoryDealGetInteger(tk, DEAL_ENTRY) != (long)DEAL_ENTRY_IN) continue;
      c++;
   }
   return c;
}

double ASB_NormalizeLot(double lot)
{
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(InpASB_MaxLot > 0.0) maxLot = MathMin(maxLot, InpASB_MaxLot);
   if(stepLot > 0.0) lot = MathFloor(lot / stepLot + 1e-9) * stepLot;
   lot = MathMax(minLot, MathMin(maxLot, lot));
   return NormalizeDouble(lot, 2);
}

// pengali lot ASB bila ARB sudah memegang posisi searah
double DUP_Factor(const bool isBuy)
{
   if(InpDUP_ASBFactor >= 1.0 || !InpEnableARB) return 1.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0 || !PositionSelectByTicket(tk)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpARB_MagicNumber) continue;
      if((PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) == isBuy)
         return MathMax(0.0, InpDUP_ASBFactor);
   }
   return 1.0;
}

double ASB_CalcLot(ENUM_ORDER_TYPE type, double entry, double sl, const double mult)
{
   if(mult <= 0.0) return 0.0;
   if(!InpASB_UseAutoLot) return ASB_NormalizeLot(InpASB_LotSize * DDT_FactorFor(DDT_MOD_ASB) * mult);

   double lossPerLot = 0.0;
   if(!OrderCalcProfit(type, _Symbol, 1.0, entry, sl, lossPerLot) || lossPerLot == 0.0)
   {
      double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      if(tickVal <= 0.0 || tickSize <= 0.0) return ASB_NormalizeLot(InpASB_LotSize);
      lossPerLot = (MathAbs(entry - sl) / tickSize) * tickVal;
   }
   lossPerLot = MathAbs(lossPerLot);
   if(lossPerLot <= 0.0) return ASB_NormalizeLot(InpASB_LotSize);

   double riskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * InpASB_RiskPercent / 100.0 * DDT_FactorFor(DDT_MOD_ASB) * mult;
   if(!RISK_MinLotOK(riskMoney, lossPerLot)) return 0.0;
   double lot = ASB_NormalizeLot(riskMoney / lossPerLot);

   double margin = 0.0;
   if(OrderCalcMargin(type, _Symbol, lot, entry, margin) && margin > 0.0)
   {
      double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
      if(margin > freeMargin * 0.9)
      {
         lot = ASB_NormalizeLot(lot * (freeMargin * 0.9) / margin);
         PrintFormat("ASB LOT dikurangi karena margin | lot=%.2f", lot);
      }
   }
   return lot;
}

bool ASB_ComputeRange()
{
   datetime t0 = g_asb_day + InpASB_RangeStartHour * 3600;
   datetime t1 = g_asb_day + InpASB_RangeEndHour * 3600;

   MqlRates rates[];
   int cnt = CopyRates(_Symbol, PERIOD_M5, t0, t1 - 1, rates);
   int expected = (InpASB_RangeEndHour - InpASB_RangeStartHour) * 12;
   if(cnt < (int)(expected * 0.66))
      return false;

   double hi = rates[0].high;
   double lo = rates[0].low;
   for(int i = 1; i < cnt; i++)
   {
      if(rates[i].high > hi) hi = rates[i].high;
      if(rates[i].low  < lo) lo = rates[i].low;
   }

   g_asb_hi = hi;
   g_asb_lo = lo;
   double width = hi - lo;
   g_asb_rangeValid = (width > 0.0);

   if(g_asb_rangeValid && (InpASB_MaxRangeATR > 0.0 || InpASB_MinRangeATR > 0.0))
   {
      int shift = iBarShift(_Symbol, PERIOD_M5, t1 - 1, false);
      double atrBuf[];
      if(shift < 0 || g_asb_atrHandle == INVALID_HANDLE ||
         CopyBuffer(g_asb_atrHandle, 0, shift, 1, atrBuf) < 1)
         return false;
      double atr = atrBuf[0];
      if(atr > 0.0)
      {
         if(InpASB_MaxRangeATR > 0.0 && width > InpASB_MaxRangeATR * atr) g_asb_rangeValid = false;
         if(InpASB_MinRangeATR > 0.0 && width < InpASB_MinRangeATR * atr) g_asb_rangeValid = false;
      }
   }

   PrintFormat("ASB RANGE %s | High=%.3f Low=%.3f Lebar=%.2f | %s",
               TimeToString(g_asb_day, TIME_DATE), g_asb_hi, g_asb_lo, width,
               g_asb_rangeValid ? "VALID" : "DILEWATI (filter)");
   return true;
}

bool ASB_EntryBlocked(string &why)
{
   why = "";
   if(InpASB_MonthlyLossPct > 0.0)
   {
      datetime ms = ModuleMonthStart(TimeCurrent());
      double pnl  = ModuleRealizedPnL(InpASB_MagicNumber, ms) + ModuleFloatingPnL(InpASB_MagicNumber);
      double base = AccountInfoDouble(ACCOUNT_BALANCE) - ModuleFloatingPnL(InpASB_MagicNumber);
      if(base > 0.0 && pnl <= -(InpASB_MonthlyLossPct / 100.0) * base)
      {
         why = StringFormat("rugi bulanan ASB %.2f", pnl);
         return true;
      }
   }
   if(InpASB_MaxSpreadPips > 0 && g_asb_pip > 0.0)
   {
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double spr = (ask - bid) / g_asb_pip;
      if(spr > InpASB_MaxSpreadPips)
      {
         why = StringFormat("spread %.1f pips > %d", spr, InpASB_MaxSpreadPips);
         return true;
      }
   }
   return false;
}

void ASB_ManageTimeExit(const int hourNow)
{
   bool friClose = (InpASB_FridayCloseHour >= 0 && ASB_IsFriday(TimeCurrent()) &&
                    hourNow >= InpASB_FridayCloseHour);
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpASB_MagicNumber) continue;

      datetime openTime = (datetime)PositionGetInteger(POSITION_TIME);
      bool oldDay = (ASB_DayStart(openTime) < g_asb_day);
      if(hourNow >= InpASB_ExitHour || oldDay || friClose)
      {
         if(asbTrade.PositionClose(ticket))
            PrintFormat("ASB TIME EXIT | #%I64u ditutup pada jam %d", ticket, hourNow);
      }
   }
}

//+------------------------------------------------------------------+
//| v3.6: trailing R untuk posisi ASB                                |
//+------------------------------------------------------------------+
void ASB_ManageTrailing()
{
   if(InpASB_TrailMode == RTRAIL_OFF) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid <= 0.0 || ask <= 0.0) return;
   int    digits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double minDist = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != (long)InpASB_MagicNumber) continue;

      bool   isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double open  = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSL = PositionGetDouble(POSITION_SL);
      double curTP = PositionGetDouble(POSITION_TP);
      long   pid   = PositionGetInteger(POSITION_IDENTIFIER);

      double R = TRL_GetR("ASBR", pid, open, curTP, InpASB_TP_R);
      if(R <= 0.0) continue;

      double profit = isBuy ? (bid - open) : (open - ask);
      double newSL  = TRL_NewSL(isBuy, open, curSL, R, profit, bid, ask, (int)InpASB_TrailMode,
                                InpASB_RStage1ActivateR, InpASB_RStage1DistR, InpASB_RStage1StepR,
                                InpASB_RStage2ActivateR, InpASB_RStage2DistR, InpASB_RStage2StepR,
                                InpASB_BETrigR, InpASB_BEOffR);

      if(MathAbs(newSL - curSL) >= _Point)
      {
         newSL = NormalizeDouble(newSL, digits);
         bool better   = isBuy ? (newSL > curSL) : (curSL <= 0.0 || newSL < curSL);
         bool tooClose = isBuy ? ((bid - newSL) < minDist) : ((newSL - ask) < minDist);
         if(better && !tooClose)
         {
            if(asbTrade.PositionModify(ticket, newSL, curTP))
               PrintFormat("ASB TRAIL | #%I64u | R=%.2f | SL %.3f -> %.3f", ticket, R, curSL, newSL);
         }
      }
   }
}

int ASB_Init()
{
   if(InpASB_RangeStartHour < 0 || InpASB_RangeStartHour >= InpASB_RangeEndHour ||
      InpASB_RangeEndHour > InpASB_EntryEndHour || InpASB_EntryEndHour > InpASB_ExitHour ||
      InpASB_ExitHour > 24)
   {
      Print("ERROR ASB: urutan jam harus Start < RangeEnd <= EntryEnd <= Exit <= 24");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpASB_MaxTradesPerDay < 1)
   {
      Print("ERROR ASB: InpASB_MaxTradesPerDay harus >= 1");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpASB_MaxConcurrent < 1)
   {
      Print("ERROR ASB: InpASB_MaxConcurrent harus >= 1");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpASB_TP_R < 0.0)
   {
      Print("ERROR ASB: InpASB_TP_R tidak boleh negatif");
      return INIT_PARAMETERS_INCORRECT;
   }

   asbTrade.SetExpertMagicNumber(InpASB_MagicNumber);
   asbTrade.SetDeviationInPoints(InpASB_Slippage);

   uint filling = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((filling & SYMBOL_FILLING_IOC) != 0)
      asbTrade.SetTypeFilling(ORDER_FILLING_IOC);
   else if((filling & SYMBOL_FILLING_FOK) != 0)
      asbTrade.SetTypeFilling(ORDER_FILLING_FOK);
   else
      asbTrade.SetTypeFilling(ORDER_FILLING_RETURN);

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   g_asb_pip = (digits == 2 || digits == 3 || digits == 5) ? _Point * 10.0 : _Point;
   if(g_asb_pip <= 0.0) g_asb_pip = _Point;

   g_asb_atrHandle = iATR(_Symbol, PERIOD_M5, InpASB_ATRPeriod);
   if(g_asb_atrHandle == INVALID_HANDLE)
   {
      Print("ERROR ASB: gagal membuat handle ATR");
      return INIT_FAILED;
   }

   g_asb_day         = ASB_DayStart(TimeCurrent());
   g_asb_rangeReady  = false;
   g_asb_rangeValid  = false;
   g_asb_lastTry     = 0;
   g_asb_lastEntry   = 0;
   g_asb_tradesToday = ASB_CountTodayEntries();
   g_asb_buyArmed    = true;
   g_asb_sellArmed   = true;

   PrintFormat("ASB v1.1 | %s | Range %02d-%02d | Entry s/d %02d | Exit %02d | TP=%.1fR | Risk=%.2f%% | MaxEntry=%d/hari | MaxConcurrent=%d | Magic=%I64u",
               _Symbol, InpASB_RangeStartHour, InpASB_RangeEndHour, InpASB_EntryEndHour,
               InpASB_ExitHour, InpASB_TP_R, InpASB_RiskPercent, InpASB_MaxTradesPerDay,
               InpASB_MaxConcurrent, InpASB_MagicNumber);
   return INIT_SUCCEEDED;
}

void ASB_Deinit()
{
   if(g_asb_atrHandle != INVALID_HANDLE)
   {
      IndicatorRelease(g_asb_atrHandle);
      g_asb_atrHandle = INVALID_HANDLE;
   }
}

void ASB_Tick()
{
   datetime now     = TimeCurrent();
   int      hourNow = ASB_HourOf(now);
   bool     friday  = ASB_IsFriday(now);

   datetime today = ASB_DayStart(now);
   if(today != g_asb_day)
   {
      g_asb_day         = today;
      g_asb_rangeReady  = false;
      g_asb_rangeValid  = false;
      g_asb_tradesToday = ASB_CountTodayEntries();
      g_asb_lastTry     = 0;
      g_asb_buyArmed    = true;
      g_asb_sellArmed   = true;
   }

   ASB_ManageTimeExit(hourNow);
   ASB_ManageTrailing();   // v3.6

   if(hourNow < InpASB_RangeEndHour) return;
   if(hourNow >= InpASB_EntryEndHour) return;
   if(friday && InpASB_FridayNoEntryHour >= 0 && hourNow >= InpASB_FridayNoEntryHour) return;
   if(g_asb_tradesToday >= InpASB_MaxTradesPerDay) return;
   if(ASB_OpenCount() >= InpASB_MaxConcurrent) return;
   if(InpASB_ReentryDelaySec > 0 && g_asb_lastEntry > 0 &&
      (now - g_asb_lastEntry) < InpASB_ReentryDelaySec) return;

   if(!g_asb_rangeReady)
   {
      if(now - g_asb_lastTry < 30) return;
      g_asb_lastTry = now;
      if(!ASB_ComputeRange()) return;
      g_asb_rangeReady = true;
   }
   if(!g_asb_rangeValid) return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(ask <= 0.0 || bid <= 0.0) return;

   // v3.51: re-arm hanya setelah harga kembali masuk range Asia.
   // Slot kedua harus breakout baru, bukan menumpuk di breakout yang sama.
   bool insideRange = (ask < g_asb_hi && bid > g_asb_lo);
   if(InpASB_MaxConcurrent <= 1 || insideRange)
   {
      g_asb_buyArmed  = true;
      g_asb_sellArmed = true;
   }

   string why = "";
   int    digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double buf    = InpASB_BufferPips * g_asb_pip;
   double minSL  = InpASB_MinSLPips * g_asb_pip;
   bool   newsBlk = NEWS_IsBlocked(now);   // v3.7

   // ---------------- BUY: tembus High range ----------------
   if(g_asb_buyArmed && ask >= g_asb_hi + buf)
   {
      if(newsBlk) { g_asb_buyArmed = false; return; }   // v3.7: sinyal di jendela berita dilewati
      if(ASB_EntryBlocked(why))
      {
         PrintFormat("ASB BUY ditolak: %s", why);
         return;
      }
      if(!CAP_Allowed(true))
      {
         Print("ASB BUY ditolak: batas posisi searah (CAP)");
         return;
      }
      double entry = ask;
      double sl    = NormalizeDouble(g_asb_lo - buf, digits);
      double risk  = entry - sl;
      if(risk < minSL)
      {
         PrintFormat("ASB BUY: SL %.1f pips < MinSL %.1f pips", risk / g_asb_pip, InpASB_MinSLPips);
         return;
      }
      double tp  = (InpASB_TP_R > 0.0) ? NormalizeDouble(entry + InpASB_TP_R * risk, digits) : 0.0;
      if(!CHASE_OK(ask, g_asb_hi + buf, g_asb_hi - g_asb_lo, true))
      {
         V38_Log("ASB BUY dilewati: harga sudah terlalu jauh dari level breakout");
         return;
      }
      double lot = ASB_CalcLot(ORDER_TYPE_BUY, entry, sl, DUP_Factor(true));
      if(lot <= 0.0)
      {
         V38_Log("ASB BUY dilewati: lot minimum melebihi batas risiko / duplikasi ARB");
         return;
      }

      PrintFormat(">> ASB BUY | Entry=%.3f SL=%.3f (%.1f pips) TP=%.3f (%.1fR) Lot=%.2f",
                  entry, sl, risk / g_asb_pip, tp, InpASB_TP_R, lot);
      if(asbTrade.Buy(lot, _Symbol, 0.0, sl, tp, "ASB_BUY"))
      {
         TRL_SetR("ASBR", TRL_PosIdFromResult(asbTrade), risk);   // v3.6
         g_asb_tradesToday++;
         g_asb_lastEntry = now;
         // Kedua arah harus re-arm setelah harga kembali ke dalam range.
         g_asb_buyArmed  = false;
         g_asb_sellArmed = false;
         if(InpASB_EnableAlerts) Alert("ASB BUY @ ", entry);
      }
      else
         PrintFormat("ASB ORDER BUY GAGAL | Code=%d | %s", asbTrade.ResultRetcode(), asbTrade.ResultRetcodeDescription());
      return;
   }

   // ---------------- SELL: tembus Low range ----------------
   if(g_asb_sellArmed && bid <= g_asb_lo - buf)
   {
      if(newsBlk) { g_asb_sellArmed = false; return; }   // v3.7: sinyal di jendela berita dilewati
      if(ASB_EntryBlocked(why))
      {
         PrintFormat("ASB SELL ditolak: %s", why);
         return;
      }
      if(!CAP_Allowed(false))
      {
         Print("ASB SELL ditolak: batas posisi searah (CAP)");
         return;
      }
      double entry = bid;
      double sl    = NormalizeDouble(g_asb_hi + buf, digits);
      double risk  = sl - entry;
      if(risk < minSL)
      {
         PrintFormat("ASB SELL: SL %.1f pips < MinSL %.1f pips", risk / g_asb_pip, InpASB_MinSLPips);
         return;
      }
      double tp  = (InpASB_TP_R > 0.0) ? NormalizeDouble(entry - InpASB_TP_R * risk, digits) : 0.0;
      if(!CHASE_OK(bid, g_asb_lo - buf, g_asb_hi - g_asb_lo, false))
      {
         V38_Log("ASB SELL dilewati: harga sudah terlalu jauh dari level breakout");
         return;
      }
      double lot = ASB_CalcLot(ORDER_TYPE_SELL, entry, sl, DUP_Factor(false));
      if(lot <= 0.0)
      {
         V38_Log("ASB SELL dilewati: lot minimum melebihi batas risiko / duplikasi ARB");
         return;
      }

      PrintFormat(">> ASB SELL | Entry=%.3f SL=%.3f (%.1f pips) TP=%.3f (%.1fR) Lot=%.2f",
                  entry, sl, risk / g_asb_pip, tp, InpASB_TP_R, lot);
      if(asbTrade.Sell(lot, _Symbol, 0.0, sl, tp, "ASB_SELL"))
      {
         TRL_SetR("ASBR", TRL_PosIdFromResult(asbTrade), risk);   // v3.6
         g_asb_tradesToday++;
         g_asb_lastEntry = now;
         // Kedua arah harus re-arm setelah harga kembali ke dalam range.
         g_asb_buyArmed  = false;
         g_asb_sellArmed = false;
         if(InpASB_EnableAlerts) Alert("ASB SELL @ ", entry);
      }
      else
         PrintFormat("ASB ORDER SELL GAGAL | Code=%d | %s", asbTrade.ResultRetcode(), asbTrade.ResultRetcodeDescription());
      return;
   }
}

//+------------------------------------------------------------------+
//| [GMP] GOLD MOMENTUM PORTFOLIO v1 (modul tambahan, BUY/SELL, 3 sub-modul)|
//|  Sub-modul: MOM (momentum candle), DON (Donchian breakout),      |
//|  RSI (RSI pullback), semua searah tren EMA M15/H1/H4/D1.         |
//|  Magic 77001/77002/77003 (berbeda dari TBO/ARB). Auto lot dari   |
//|  risiko % saldo. Proteksi (harian/bulanan/kill switch) memakai   |
//|  equity SELURUH akun, tapi hanya menutup/menghentikan modul GMP. |
//+------------------------------------------------------------------+
input group "=== [GMP] 0. MASTER ==="
input bool   InpGMP_Enable       = true;     // Aktifkan seluruh modul GMP (Momentum Portfolio)
input bool   InpGMP_EnableMOM        = true;     // Aktifkan modul Momentum
input bool   InpGMP_EnableDON        = false;     // Aktifkan modul Donchian breakout
input bool   InpGMP_EnableRSI        = false;     // Aktifkan modul RSI pullback
input bool   InpGMP_AllowBuy         = true;     // Izinkan BUY
input bool   InpGMP_AllowSell        = false;     // Izinkan SELL
input double InpGMP_SellRiskFactor   = 0.5;      // Pengali risiko untuk SELL (0.5 = separuh)
input int    InpGMP_MaxTotalPositions = 3;       // Maksimum posisi terbuka total (semua modul)
input long   InpGMP_MagicMOM         = 77001;    // Magic number MOM
input long   InpGMP_MagicDON         = 77002;    // Magic number DON
input long   InpGMP_MagicRSI         = 77003;    // Magic number RSI

input group "=== [GMP] 1. FILTER TREN (EMA, bar HTF tertutup) ==="
input int    InpGMP_TrendMinAligned  = 3;        // Minimal jumlah TF searah (1..4); riset = 4
input int    InpGMP_M15Fast          = 50;       // M15 EMA cepat
input int    InpGMP_M15Slow          = 200;      // M15 EMA lambat
input int    InpGMP_H1Fast           = 50;       // H1 EMA cepat
input int    InpGMP_H1Slow           = 200;      // H1 EMA lambat
input int    InpGMP_H4Fast           = 50;       // H4 EMA cepat
input int    InpGMP_H4Slow           = 200;      // H4 EMA lambat
input int    InpGMP_D1Fast           = 20;       // D1 EMA cepat
input int    InpGMP_D1Slow           = 50;       // D1 EMA lambat

input group "=== [GMP] 2. UMUM SINYAL / EXIT ==="
input int    InpGMP_ATRPeriod        = 14;       // Periode ATR (M5)
input double InpGMP_TPR              = 12.0;      // TP = x * SL awal (0 = tanpa TP)
input group "=== [GMP] 2b. Trailing R (v3.6) ==="
input ENUM_RTRAIL_MODE InpGMP_TrailMode = RTRAIL_OFF; // Mode trailing GMP (OFF = perilaku v3.51; BE_TRAIL dianggap CLASSIC)
input double InpGMP_RStage1ActivateR = 2.0;   // Tahap 1: aktif saat profit >= x R
input double InpGMP_RStage1DistR     = 1.0;   // Tahap 1: jarak SL dari harga (x R)
input double InpGMP_RStage1StepR     = 0.2;   // Tahap 1: langkah minimum SL (x R)
input double InpGMP_RStage2ActivateR = 4.0;   // Tahap 2 (R-MULTI): aktif saat profit >= x R
input double InpGMP_RStage2DistR     = 0.7;   // Tahap 2: jarak SL (x R)
input double InpGMP_RStage2StepR     = 0.2;   // Tahap 2: langkah minimum SL (x R)

input group "=== [GMP] 3. MODUL MOMENTUM ==="
input double InpGMP_MOM_Risk         = 0.938;      // Risiko per trade (% saldo)
input double InpGMP_MOM_BodyATR      = 1.75;      // Body candle minimal (x ATR)
input double InpGMP_MOM_SLATR        = 2.0;      // SL (x ATR)
input double InpGMP_MOM_TrigR        = 0.6;     // Kunci profit aktif di (x R)
input double InpGMP_MOM_LockR        = 0.05;     // SL dikunci di entry + (x R)
input int    InpGMP_MOM_MaxBars      = 576;      // Time stop (bar M5; 576 = 48 jam)

input group "=== [GMP] 4. MODUL DONCHIAN ==="
input double InpGMP_DON_Risk         = 0.562;      // Risiko per trade (% saldo)
input int    InpGMP_DON_Lookback     = 96;       // Lookback bar M5
input double InpGMP_DON_SLATR        = 3.0;      // SL (x ATR)
input double InpGMP_DON_TrigR        = 0.60;     // Kunci profit aktif di (x R)
input double InpGMP_DON_LockR        = 0.05;     // SL dikunci di entry + (x R)
input int    InpGMP_DON_MaxBars      = 576;      // Time stop (bar M5)

input group "=== [GMP] 5. MODUL RSI PULLBACK ==="
input double InpGMP_RSI_Risk         = 0.75;      // Risiko per trade (% saldo)
input int    InpGMP_RSI_Period       = 14;       // Periode RSI (M5)
input double InpGMP_RSI_Level        = 30.0;     // Level (BUY: cross naik; SELL: 100-level cross turun)
input double InpGMP_RSI_SLATR        = 3.0;      // SL (x ATR)
input double InpGMP_RSI_TrigR        = 0.75;     // Kunci profit aktif di (x R)
input double InpGMP_RSI_LockR        = 0.05;     // SL dikunci di entry + (x R)
input int    InpGMP_RSI_MaxBars      = 576;      // Time stop (bar M5)

input group "=== [GMP] 6. FILTER EKSEKUSI ==="
input int    InpGMP_MaxSpreadPts     = 400;      // Spread maksimum (point; 400 = $0.40 di XAUUSDc 3 digit)
input bool   InpGMP_UseTimeFilter    = true;    // Batasi jam entry (jam server)
input int    InpGMP_StartHour        = 0;        // Jam mulai entry
input int    InpGMP_EndHour          = 20;       // Jam akhir entry (eksklusif)
input int    InpGMP_FridayNoEntryHour = -1;      // Jumat: stop entry baru mulai jam ini (-1 = nonaktif)
input int    InpGMP_FridayCloseHour  = -1;       // Jumat: tutup semua posisi mulai jam ini (-1 = nonaktif)
input int    InpGMP_SlippagePts      = 50;       // Deviation/slippage maksimum (point)

input group "=== [GMP] 7. LOT & PROTEKSI ==="
input double InpGMP_MaxLot           = 5.0;      // Lot maksimum per posisi
input double InpGMP_DailyLossPct     = 3.0;      // Stop entry baru jika equity turun >= % dari awal hari (0 = off)
input double InpGMP_MonthlyLossPct   = 10.0;     // Stop entry baru jika equity turun >= % dari awal bulan (0 = off)
input double InpGMP_KillSwitchPct    = 25.0;      // Kill switch: DD dari puncak equity >= % -> tutup semua & berhenti (0 = off)
input bool   InpGMP_ResetKill        = false;    // Set true sekali untuk mereset kill switch lalu kembalikan ke false

//+------------------------------------------------------------------+
//| [DDT v3.5] drawdown per modul                                    |
//|  PnL modul = realized (seluruh history) + floating modul.        |
//|  DD modul = (puncak PnL modul - PnL sekarang) / puncak equity    |
//|  akun. Pembagi puncak akun membuat skala threshold tetap sama    |
//|  dengan DDT global (4%/10% dari puncak akun), tetapi hanya PnL    |
//|  modul itu yang dihitung. Jadi DD ASB tidak memotong lot         |
//|  ARB/GMP/TBO.                                                     |
//+------------------------------------------------------------------+
double DDT_ModulePnL(const int moduleId)
{
   double pnl = 0.0;
   datetime since = (datetime)0;

   if(moduleId == DDT_MOD_TBO)
      pnl = ModuleRealizedPnL(InpTBO_MagicNumber, since) +
            ModuleFloatingPnL(InpTBO_MagicNumber);
   else if(moduleId == DDT_MOD_ARB)
      pnl = ModuleRealizedPnL(InpARB_MagicNumber, since) +
            ModuleFloatingPnL(InpARB_MagicNumber);
   else if(moduleId == DDT_MOD_ASB)
      pnl = ModuleRealizedPnL(InpASB_MagicNumber, since) +
            ModuleFloatingPnL(InpASB_MagicNumber);
   else if(moduleId == DDT_MOD_GMP)
   {
      ulong mm[3];
      mm[0] = (ulong)InpGMP_MagicMOM;
      mm[1] = (ulong)InpGMP_MagicDON;
      mm[2] = (ulong)InpGMP_MagicRSI;
      for(int i = 0; i < 3; i++)
         pnl += ModuleRealizedPnL(mm[i], since) + ModuleFloatingPnL(mm[i]);
   }

   return pnl;
}

void DDT_ModuleInit()
{
   for(int i = 0; i < 4; i++)
   {
      g_ddt_modPeakPnl[i] = DDT_ModulePnL(i);
      g_ddt_modLastF[i]   = 1.0;
   }
   PrintFormat("DDT per modul: puncak PnL awal TBO=%.2f ARB=%.2f ASB=%.2f GMP=%.2f | ASB %s",
               g_ddt_modPeakPnl[DDT_MOD_TBO], g_ddt_modPeakPnl[DDT_MOD_ARB],
               g_ddt_modPeakPnl[DDT_MOD_ASB], g_ddt_modPeakPnl[DDT_MOD_GMP],
               InpDDT_ExcludeASB ? "dikecualikan" : "ikut DDT");
}

double DDT_FactorFor(const int moduleId)
{
   if(!InpDDT_Enable) return 1.0;
   if(moduleId == DDT_MOD_ASB && InpDDT_ExcludeASB) return 1.0;
   if(!InpDDT_PerModule) return DDT_Factor();
   if(moduleId < 0 || moduleId > 3) return 1.0;

   // Update puncak equity akun (dipakai sebagai pembagi skala %).
   double acct = DDT_Value();
   if(acct > g_ddt_peak)
   {
      g_ddt_peak = acct;
      if(MQLInfoInteger(MQL_TESTER) == 0) GlobalVariableSet(g_ddt_gv + "peak", g_ddt_peak);
   }

   double pnl = DDT_ModulePnL(moduleId);
   if(pnl > g_ddt_modPeakPnl[moduleId])
      g_ddt_modPeakPnl[moduleId] = pnl;

   double dd = (g_ddt_peak > 0.0)
             ? (g_ddt_modPeakPnl[moduleId] - pnl) / g_ddt_peak * 100.0
             : 0.0;
   if(dd < 0.0) dd = 0.0;

   double f = 1.0;
   if(InpDDT_Thr1Pct > 0.0 && dd >= InpDDT_Thr1Pct) f = InpDDT_Factor1;
   if(InpDDT_Thr2Pct > 0.0 && dd >= InpDDT_Thr2Pct) f = InpDDT_Factor2;

   if(f != g_ddt_modLastF[moduleId])
   {
      string nm = "GMP";
      if(moduleId == DDT_MOD_TBO) nm = "TBO";
      else if(moduleId == DDT_MOD_ARB) nm = "ARB";
      else if(moduleId == DDT_MOD_ASB) nm = "ASB";
      PrintFormat("DDT %s: PnL %.2f | puncak PnL %.2f | DD %.1f%% dari equity peak %.2f -> lot x%.2f",
                  nm, pnl, g_ddt_modPeakPnl[moduleId], dd, g_ddt_peak, f);
      g_ddt_modLastF[moduleId] = f;
   }
   return f;
}

//--- konstanta
#define GMP_NMOD 3
#define GMP_NAME "GMP"

//--- global
CTrade   gmp_trade;
int      gmp_hATR=INVALID_HANDLE, gmp_hRSI=INVALID_HANDLE;
int      gmp_hf[4], gmp_hs[4];                 // handle EMA cepat/lambat: M15,H1,H4,D1
datetime gmp_lastBar=0;
bool     gmp_ready=false;

bool     gmp_en[GMP_NMOD];
long     gmp_magic[GMP_NMOD];
double   gmp_risk[GMP_NMOD], gmp_slMult[GMP_NMOD], gmp_trig[GMP_NMOD], gmp_lock[GMP_NMOD];
int      gmp_maxBars[GMP_NMOD];
string   gmp_tag[GMP_NMOD];

int      gmp_dayKey=0, gmp_monKey=0;
double   gmp_dayStartEq=0.0, gmp_monStartEq=0.0, gmp_peakEq=0.0;
bool     gmp_killed=false;
string   gmp_gv="";

//+------------------------------------------------------------------+
//| helper GlobalVariable                                            |
//+------------------------------------------------------------------+
void GMP_GVSet(const string key,const double v){ GlobalVariableSet(gmp_gv+key,v); }
double GMP_GVGet(const string key,const double def)
{
   if(GlobalVariableCheck(gmp_gv+key)) return GlobalVariableGet(gmp_gv+key);
   return def;
}

//+------------------------------------------------------------------+
int GMP_Init()
{
   for(int i0=0;i0<4;i0++){ gmp_hf[i0]=INVALID_HANDLE; gmp_hs[i0]=INVALID_HANDLE; }
   if((ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE)!=ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
      Print("PERINGATAN: akun bukan HEDGING. Posisi antar modul bisa saling netting. Gunakan akun hedging.");

   if(InpGMP_TrendMinAligned<1 || InpGMP_TrendMinAligned>4){ Print("InpGMP_TrendMinAligned harus 1..4"); return INIT_PARAMETERS_INCORRECT; }
   if(InpGMP_MaxTotalPositions<1){ Print("InpGMP_MaxTotalPositions >= 1"); return INIT_PARAMETERS_INCORRECT; }
   if(InpGMP_DON_Lookback<5){ Print("InpGMP_DON_Lookback terlalu kecil"); return INIT_PARAMETERS_INCORRECT; }

   //--- konfigurasi modul
   gmp_en[0]=InpGMP_EnableMOM; gmp_magic[0]=InpGMP_MagicMOM; gmp_risk[0]=InpGMP_MOM_Risk; gmp_slMult[0]=InpGMP_MOM_SLATR; gmp_trig[0]=InpGMP_MOM_TrigR; gmp_lock[0]=InpGMP_MOM_LockR; gmp_maxBars[0]=InpGMP_MOM_MaxBars; gmp_tag[0]=GMP_NAME+"_MOM";
   gmp_en[1]=InpGMP_EnableDON; gmp_magic[1]=InpGMP_MagicDON; gmp_risk[1]=InpGMP_DON_Risk; gmp_slMult[1]=InpGMP_DON_SLATR; gmp_trig[1]=InpGMP_DON_TrigR; gmp_lock[1]=InpGMP_DON_LockR; gmp_maxBars[1]=InpGMP_DON_MaxBars; gmp_tag[1]=GMP_NAME+"_DON";
   gmp_en[2]=InpGMP_EnableRSI; gmp_magic[2]=InpGMP_MagicRSI; gmp_risk[2]=InpGMP_RSI_Risk; gmp_slMult[2]=InpGMP_RSI_SLATR; gmp_trig[2]=InpGMP_RSI_TrigR; gmp_lock[2]=InpGMP_RSI_LockR; gmp_maxBars[2]=InpGMP_RSI_MaxBars; gmp_tag[2]=GMP_NAME+"_RSI";

   for(int m=0;m<GMP_NMOD;m++)
   {
      if(gmp_slMult[m]<=0.0 || gmp_risk[m]<=0.0 || gmp_trig[m]<=0.0 || gmp_lock[m]<0.0 || gmp_lock[m]>=gmp_trig[m])
      { PrintFormat("Parameter modul %d tidak valid (SL>0, risk>0, 0<=Lock<Trig)",m); return INIT_PARAMETERS_INCORRECT; }
   }

   //--- indikator
   gmp_hATR=iATR(_Symbol,PERIOD_M5,InpGMP_ATRPeriod);
   gmp_hRSI=iRSI(_Symbol,PERIOD_M5,InpGMP_RSI_Period,PRICE_CLOSE);
   gmp_hf[0]=iMA(_Symbol,PERIOD_M15,InpGMP_M15Fast,0,MODE_EMA,PRICE_CLOSE); gmp_hs[0]=iMA(_Symbol,PERIOD_M15,InpGMP_M15Slow,0,MODE_EMA,PRICE_CLOSE);
   gmp_hf[1]=iMA(_Symbol,PERIOD_H1 ,InpGMP_H1Fast ,0,MODE_EMA,PRICE_CLOSE); gmp_hs[1]=iMA(_Symbol,PERIOD_H1 ,InpGMP_H1Slow ,0,MODE_EMA,PRICE_CLOSE);
   gmp_hf[2]=iMA(_Symbol,PERIOD_H4 ,InpGMP_H4Fast ,0,MODE_EMA,PRICE_CLOSE); gmp_hs[2]=iMA(_Symbol,PERIOD_H4 ,InpGMP_H4Slow ,0,MODE_EMA,PRICE_CLOSE);
   gmp_hf[3]=iMA(_Symbol,PERIOD_D1 ,InpGMP_D1Fast ,0,MODE_EMA,PRICE_CLOSE); gmp_hs[3]=iMA(_Symbol,PERIOD_D1 ,InpGMP_D1Slow ,0,MODE_EMA,PRICE_CLOSE);

   bool ok=(gmp_hATR!=INVALID_HANDLE && gmp_hRSI!=INVALID_HANDLE);
   for(int i=0;i<4;i++) if(gmp_hf[i]==INVALID_HANDLE || gmp_hs[i]==INVALID_HANDLE) ok=false;
   if(!ok){ Print("Gagal membuat handle indikator"); return INIT_FAILED; }

   gmp_trade.SetDeviationInPoints(InpGMP_SlippagePts);
   gmp_trade.SetTypeFillingBySymbol(_Symbol);

   //--- state proteksi (persisten)
   gmp_gv=StringFormat("%s_%I64d_%s_",GMP_NAME,AccountInfoInteger(ACCOUNT_LOGIN),_Symbol);
   if(InpGMP_ResetKill){ GMP_GVSet("killed",0.0); GMP_GVSet("peak",CMB_Equity()); Print("Kill switch direset."); }
   gmp_killed=(GMP_GVGet("killed",0.0)>0.5);
   gmp_peakEq=GMP_GVGet("peak",CMB_Equity());
   gmp_dayKey=(int)GMP_GVGet("dayKey",0); gmp_dayStartEq=GMP_GVGet("dayStart",CMB_Equity());
   gmp_monKey=(int)GMP_GVGet("monKey",0); gmp_monStartEq=GMP_GVGet("monStart",CMB_Equity());

   gmp_lastBar=iTime(_Symbol,PERIOD_M5,0);
   gmp_ready=true;
   PrintFormat("%s v1 siap | %s | TrendMin=%d | Risk MOM/DON/RSI=%.2f/%.2f/%.2f%% | SellFactor=%.2f | MaxPos=%d",
               GMP_NAME,_Symbol,InpGMP_TrendMinAligned,InpGMP_MOM_Risk,InpGMP_DON_Risk,InpGMP_RSI_Risk,InpGMP_SellRiskFactor,InpGMP_MaxTotalPositions);
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
void GMP_Deinit()
{
   if(gmp_hATR!=INVALID_HANDLE) IndicatorRelease(gmp_hATR);
   if(gmp_hRSI!=INVALID_HANDLE) IndicatorRelease(gmp_hRSI);
   for(int i=0;i<4;i++){ if(gmp_hf[i]!=INVALID_HANDLE) IndicatorRelease(gmp_hf[i]); if(gmp_hs[i]!=INVALID_HANDLE) IndicatorRelease(gmp_hs[i]); }
}

//+------------------------------------------------------------------+
//| indeks modul dari magic                                          |
//+------------------------------------------------------------------+
int GMP_ModuleOfMagic(const long mg)
{
   for(int m=0;m<GMP_NMOD;m++) if(gmp_magic[m]==mg) return m;
   return -1;
}

int GMP_CountPositions(const int moduleIdx=-1)
{
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong tk=PositionGetTicket(i); if(tk==0) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      int m=GMP_ModuleOfMagic(PositionGetInteger(POSITION_MAGIC)); if(m<0) continue;
      if(moduleIdx<0 || moduleIdx==m) n++;
   }
   return n;
}

void GMP_CloseAllOurPositions(const string why)
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong tk=PositionGetTicket(i); if(tk==0) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      if(GMP_ModuleOfMagic(PositionGetInteger(POSITION_MAGIC))<0) continue;
      if(!gmp_trade.PositionClose(tk)) PrintFormat("Gagal tutup #%I64u (%s): %d",tk,why,GetLastError());
   }
}

//+------------------------------------------------------------------+
//| baca buffer indikator di shift 1 (bar tertutup)                  |
//+------------------------------------------------------------------+
bool GMP_ReadBuf1(const int handle,double &val)
{
   double b[];
   ArraySetAsSeries(b,true);
   if(CopyBuffer(handle,0,1,1,b)!=1) return false;
   val=b[0];
   return true;
}

//--- jumlah TF yang searah
int GMP_HTFAligned(const bool isBuy)
{
   int cnt=0;
   for(int i=0;i<4;i++)
   {
      double f,s;
      if(!GMP_ReadBuf1(gmp_hf[i],f) || !GMP_ReadBuf1(gmp_hs[i],s)) return 0;
      if(isBuy){ if(f>s) cnt++; }
      else     { if(f<s) cnt++; }
   }
   return cnt;
}

//+------------------------------------------------------------------+
//| sinyal modul m pada bar M5 yang baru tertutup: +1 buy, -1 sell   |
//+------------------------------------------------------------------+
int GMP_GetSignal(const int m)
{
   double a;
   if(!GMP_ReadBuf1(gmp_hATR,a) || a<=0.0) return 0;

   int dir=0;
   MqlRates r[];
   ArraySetAsSeries(r,true);

   if(m==0) // MOMENTUM
   {
      if(CopyRates(_Symbol,PERIOD_M5,1,1,r)!=1) return 0;
      double body=MathAbs(r[0].close-r[0].open);
      if(body>=InpGMP_MOM_BodyATR*a)
      {
         if(r[0].close>r[0].open) dir=1;
         else if(r[0].close<r[0].open) dir=-1;
      }
   }
   else if(m==1) // DONCHIAN
   {
      int n=InpGMP_DON_Lookback;
      if(CopyRates(_Symbol,PERIOD_M5,1,n+1,r)!=n+1) return 0;
      double hh=-DBL_MAX, ll=DBL_MAX;
      for(int k=1;k<=n;k++){ if(r[k].high>hh) hh=r[k].high; if(r[k].low<ll) ll=r[k].low; }
      if(r[0].close>hh) dir=1;
      else if(r[0].close<ll) dir=-1;
   }
   else // RSI PULLBACK
   {
      double rs[];
      ArraySetAsSeries(rs,true);
      if(CopyBuffer(gmp_hRSI,0,1,2,rs)!=2) return 0;
      if(rs[1]<InpGMP_RSI_Level && rs[0]>=InpGMP_RSI_Level) dir=1;
      else if(rs[1]>(100.0-InpGMP_RSI_Level) && rs[0]<=(100.0-InpGMP_RSI_Level)) dir=-1;
   }

   if(dir==0) return 0;
   if(dir==1 && !InpGMP_AllowBuy) return 0;
   if(dir==-1 && !InpGMP_AllowSell) return 0;
   if(GMP_HTFAligned(dir==1)<InpGMP_TrendMinAligned) return 0;
   return dir;
}

//+------------------------------------------------------------------+
//| lot berdasarkan risiko % saldo                                   |
//+------------------------------------------------------------------+
double GMP_NormLot(double lot)
{
   double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   double mn=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   double mx=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   if(InpGMP_MaxLot>0.0) mx=MathMin(mx,InpGMP_MaxLot);
   if(step<=0.0) step=0.01;
   lot=MathFloor(lot/step+1e-9)*step;
   if(lot<mn) return 0.0;      // risiko minimum melebihi budget -> tolak
   if(lot>mx) lot=mx;
   return NormalizeDouble(lot,2);
}

double GMP_CalcLot(const ENUM_ORDER_TYPE type,const double entry,const double sl,const double riskPct)
{
   double lossPerLot=0.0;
   if(!OrderCalcProfit(type,_Symbol,1.0,entry,sl,lossPerLot) || lossPerLot==0.0)
   {
      double tv=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE);
      double ts=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
      if(tv<=0.0 || ts<=0.0) return 0.0;
      lossPerLot=(MathAbs(entry-sl)/ts)*tv;
   }
   lossPerLot=MathAbs(lossPerLot);
   if(lossPerLot<=0.0) return 0.0;

   double riskMoney=AccountInfoDouble(ACCOUNT_BALANCE)*riskPct/100.0*DDT_FactorFor(DDT_MOD_GMP);
   double lot=GMP_NormLot(riskMoney/lossPerLot);
   if(lot<=0.0) return 0.0;

   double margin=0.0;
   if(OrderCalcMargin(type,_Symbol,lot,entry,margin) && margin>0.0)
   {
      double fm=AccountInfoDouble(ACCOUNT_MARGIN_FREE);
      if(margin>fm*0.9)
      {
         lot=GMP_NormLot(lot*(fm*0.9)/margin);
         PrintFormat("Lot dikurangi karena margin: %.2f",lot);
      }
   }
   return lot;
}

//+------------------------------------------------------------------+
//| buka posisi                                                      |
//+------------------------------------------------------------------+
bool GMP_OpenTrade(const int m,const int dir)
{
   double a;
   if(!GMP_ReadBuf1(gmp_hATR,a) || a<=0.0) return false;

   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   if(ask<=0.0 || bid<=0.0) return false;

   double slD=gmp_slMult[m]*a;
   double stopsLvl=(double)SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL)*_Point;
   if(slD<=stopsLvl+(ask-bid)){ PrintFormat("%s: SL terlalu dekat (%.3f)",gmp_tag[m],slD); return false; }

   double riskPct=gmp_risk[m]*(dir==-1?InpGMP_SellRiskFactor:1.0);
   if(riskPct<=0.0) return false;
   if(!CAP_Allowed(dir==1)) return false;

   gmp_trade.SetExpertMagicNumber((ulong)gmp_magic[m]);
   bool ok=false;

   if(dir==1)
   {
      double sl=NormalizeDouble(ask-slD,_Digits);
      double tp=(InpGMP_TPR>0.0)?NormalizeDouble(ask+InpGMP_TPR*slD,_Digits):0.0;
      double lot=GMP_CalcLot(ORDER_TYPE_BUY,ask,sl,riskPct);
      if(lot<=0.0){ PrintFormat("%s BUY ditolak: lot 0 (risiko %.2f%%, SL %.2f)",gmp_tag[m],riskPct,slD); return false; }
      ok=gmp_trade.Buy(lot,_Symbol,0.0,sl,tp,gmp_tag[m]);
      if(ok) TRL_SetR("GMPR",TRL_PosIdFromResult(gmp_trade),slD);   // v3.6
      PrintFormat(">> %s BUY lot=%.2f entry~%.2f SL=%.2f (R=%.2f, ATR=%.2f) TP=%.2f | ok=%d ret=%u",gmp_tag[m],lot,ask,sl,slD,a,tp,ok,gmp_trade.ResultRetcode());
   }
   else
   {
      double sl=NormalizeDouble(bid+slD,_Digits);
      double tp=(InpGMP_TPR>0.0)?NormalizeDouble(bid-InpGMP_TPR*slD,_Digits):0.0;
      double lot=GMP_CalcLot(ORDER_TYPE_SELL,bid,sl,riskPct);
      if(lot<=0.0){ PrintFormat("%s SELL ditolak: lot 0 (risiko %.2f%%, SL %.2f)",gmp_tag[m],riskPct,slD); return false; }
      ok=gmp_trade.Sell(lot,_Symbol,0.0,sl,tp,gmp_tag[m]);
      if(ok) TRL_SetR("GMPR",TRL_PosIdFromResult(gmp_trade),slD);   // v3.6
      PrintFormat(">> %s SELL lot=%.2f entry~%.2f SL=%.2f (R=%.2f, ATR=%.2f) TP=%.2f | ok=%d ret=%u",gmp_tag[m],lot,bid,sl,slD,a,tp,ok,gmp_trade.ResultRetcode());
   }
   return ok;
}

//+------------------------------------------------------------------+
//| kelola posisi: kunci profit + time stop + Jumat                  |
//+------------------------------------------------------------------+
void GMP_ManagePositions()
{
   MqlDateTime t; TimeToStruct(TimeCurrent(),t);
   bool fridayClose=(InpGMP_FridayCloseHour>=0 && t.day_of_week==5 && t.hour>=InpGMP_FridayCloseHour);

   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   double stopsLvl=(double)SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL)*_Point;
   double eps=2.0*_Point;

   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong tk=PositionGetTicket(i); if(tk==0) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      int m=GMP_ModuleOfMagic(PositionGetInteger(POSITION_MAGIC)); if(m<0) continue;

      ENUM_POSITION_TYPE pt=(ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      double open=PositionGetDouble(POSITION_PRICE_OPEN);
      double sl=PositionGetDouble(POSITION_SL);
      double tp=PositionGetDouble(POSITION_TP);
      datetime ot=(datetime)PositionGetInteger(POSITION_TIME);

      //--- Jumat close
      if(fridayClose){ if(!gmp_trade.PositionClose(tk)) PrintFormat("Gagal tutup Jumat #%I64u",tk); continue; }

      //--- time stop
      int bars=iBarShift(_Symbol,PERIOD_M5,ot,false);
      if(bars>=gmp_maxBars[m])
      {
         PrintFormat("%s time stop #%I64u (%d bar)",gmp_tag[m],tk,bars);
         if(!gmp_trade.PositionClose(tk)) PrintFormat("Gagal time stop #%I64u: %d",tk,GetLastError());
         continue;
      }

      //--- kunci profit (sekali)
      if(sl<=0.0) continue;
      bool didLock=false;   // v3.6
      if(pt==POSITION_TYPE_BUY)
      {
         if(sl<open-eps)  // belum dikunci
         {
            double R=open-sl;
            if(R>0.0 && bid>=open+gmp_trig[m]*R)
            {
               double nsl=NormalizeDouble(open+gmp_lock[m]*R,_Digits);
               if(nsl>sl && nsl<bid-stopsLvl)
               {
                  if(gmp_trade.PositionModify(tk,nsl,tp)){ didLock=true; PrintFormat("%s lock BUY #%I64u SL -> %.2f (R=%.2f)",gmp_tag[m],tk,nsl,R); }
               }
            }
         }
      }
      else
      {
         if(sl>open+eps)  // belum dikunci
         {
            double R=sl-open;
            if(R>0.0 && ask<=open-gmp_trig[m]*R)
            {
               double nsl=NormalizeDouble(open-gmp_lock[m]*R,_Digits);
               if(nsl<sl && nsl>ask+stopsLvl)
               {
                  if(gmp_trade.PositionModify(tk,nsl,tp)){ didLock=true; PrintFormat("%s lock SELL #%I64u SL -> %.2f (R=%.2f)",gmp_tag[m],tk,nsl,R); }
               }
            }
         }
      }

      //--- v3.6: trailing R (setelah kunci profit; dilewati pada tick saat lock baru dipasang)
      if(InpGMP_TrailMode!=RTRAIL_OFF && !didLock)
      {
         bool   isB=(pt==POSITION_TYPE_BUY);
         long   pid=PositionGetInteger(POSITION_IDENTIFIER);
         double Rt=TRL_GetR("GMPR",pid,open,tp,InpGMP_TPR);
         if(Rt>0.0)
         {
            double prof=isB?(bid-open):(open-ask);
            int    tmode=(InpGMP_TrailMode==RTRAIL_R_MULTI)?RTRAIL_R_MULTI:RTRAIL_R_CLASSIC;
            double nsl2=TRL_NewSL(isB,open,sl,Rt,prof,bid,ask,tmode,
                                  InpGMP_RStage1ActivateR,InpGMP_RStage1DistR,InpGMP_RStage1StepR,
                                  InpGMP_RStage2ActivateR,InpGMP_RStage2DistR,InpGMP_RStage2StepR,
                                  9999.0,0.0);
            if(MathAbs(nsl2-sl)>=_Point)
            {
               nsl2=NormalizeDouble(nsl2,_Digits);
               bool ok2=isB?(nsl2>sl && nsl2<bid-stopsLvl):(nsl2<sl && nsl2>ask+stopsLvl);
               if(ok2 && gmp_trade.PositionModify(tk,nsl2,tp))
                  PrintFormat("%s TRAIL #%I64u R=%.2f SL %.2f -> %.2f",gmp_tag[m],tk,Rt,sl,nsl2);
            }
         }
      }
   }
}

//+------------------------------------------------------------------+
//| proteksi akun                                                    |
//+------------------------------------------------------------------+
void GMP_UpdateGuards()
{
   double eq=CMB_Equity();
   MqlDateTime t; TimeToStruct(TimeCurrent(),t);
   int dk=t.year*1000+t.day_of_year;
   int mk=t.year*100+t.mon;

   if(dk!=gmp_dayKey){ gmp_dayKey=dk; gmp_dayStartEq=eq; GMP_GVSet("dayKey",(double)gmp_dayKey); GMP_GVSet("dayStart",gmp_dayStartEq); }
   if(mk!=gmp_monKey){ gmp_monKey=mk; gmp_monStartEq=eq; GMP_GVSet("monKey",(double)gmp_monKey); GMP_GVSet("monStart",gmp_monStartEq); }

   if(eq>gmp_peakEq){ gmp_peakEq=eq; GMP_GVSet("peak",gmp_peakEq); }

   if(!gmp_killed && InpGMP_KillSwitchPct>0.0 && gmp_peakEq>0.0 && (gmp_peakEq-eq)/gmp_peakEq*100.0>=InpGMP_KillSwitchPct)
   {
      gmp_killed=true; GMP_GVSet("killed",1.0);
      PrintFormat("KILL SWITCH: DD %.1f%% dari puncak equity. Semua posisi ditutup, EA berhenti entry.",(gmp_peakEq-eq)/gmp_peakEq*100.0);
      GMP_CloseAllOurPositions("kill switch");
   }
}

bool GMP_EntryAllowed()
{
   if(gmp_killed) return false;
   if(NEWS_IsBlocked(TimeCurrent())) return false;   // v3.7: filter berita
   double eq=CMB_Equity();

   if(InpGMP_DailyLossPct>0.0 && gmp_dayStartEq>0.0 && (eq-gmp_dayStartEq)/gmp_dayStartEq*100.0<=-InpGMP_DailyLossPct) return false;
   if(InpGMP_MonthlyLossPct>0.0 && gmp_monStartEq>0.0 && (eq-gmp_monStartEq)/gmp_monStartEq*100.0<=-InpGMP_MonthlyLossPct) return false;

   MqlDateTime t; TimeToStruct(TimeCurrent(),t);
   if(InpGMP_UseTimeFilter && (t.hour<InpGMP_StartHour || t.hour>=InpGMP_EndHour)) return false;
   if(InpGMP_FridayNoEntryHour>=0 && t.day_of_week==5 && t.hour>=InpGMP_FridayNoEntryHour) return false;
   if(InpGMP_FridayCloseHour>=0 && t.day_of_week==5 && t.hour>=InpGMP_FridayCloseHour) return false;

   if((int)SymbolInfoInteger(_Symbol,SYMBOL_SPREAD)>InpGMP_MaxSpreadPts) return false;
   if(!MQLInfoInteger(MQL_TESTER) && !TerminalInfoInteger(TERMINAL_TRADE_ALLOWED)) return false;
   return true;
}

//+------------------------------------------------------------------+
void GMP_Tick()
{
   if(!gmp_ready) return;

   GMP_UpdateGuards();
   GMP_ManagePositions();

   //--- sinyal hanya di bar M5 baru
   datetime bt=iTime(_Symbol,PERIOD_M5,0);
   if(bt==0 || bt==gmp_lastBar) return;
   gmp_lastBar=bt;

   if(!GMP_EntryAllowed()) return;

   for(int m=0;m<GMP_NMOD;m++)
   {
      if(!gmp_en[m]) continue;
      if(GMP_CountPositions()>=InpGMP_MaxTotalPositions) break;
      if(GMP_CountPositions(m)>0) continue;           // 1 posisi per modul

      int dir=GMP_GetSignal(m);
      if(dir==0) continue;
      GMP_OpenTrade(m,dir);
   }
}
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| [GUARD] hard equity drawdown akun (v3.5)                          |
//|  Equity turun >= InpDDGuard_MaxPct dari puncak -> tutup semua     |
//|  posisi EA (opsional) dan blok entry baru sampai EA di-restart.   |
//+------------------------------------------------------------------+
bool EA_OwnMagic(const long mg)
{
   return (mg == (long)InpTBO_MagicNumber ||
           mg == (long)InpARB_MagicNumber ||
           mg == (long)InpASB_MagicNumber ||
           mg == InpGMP_MagicMOM || mg == InpGMP_MagicDON || mg == InpGMP_MagicRSI);
}

void DDGuard_CloseAllPositions()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0 || !PositionSelectByTicket(tk)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(!EA_OwnMagic(PositionGetInteger(POSITION_MAGIC))) continue;
      if(g_ddg_trade.PositionClose(tk))
         PrintFormat("GUARD DD: posisi #%I64u ditutup", tk);
      else
         PrintFormat("GUARD DD: gagal tutup #%I64u (ret=%u)", tk, g_ddg_trade.ResultRetcode());
   }
}

void DDGuard_Init()
{
   g_ddg_gv = StringFormat("DDG_%I64d", AccountInfoInteger(ACCOUNT_LOGIN));

   g_ddg_trade.SetDeviationInPoints(50);
   uint filling = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((filling & SYMBOL_FILLING_IOC) != 0)
      g_ddg_trade.SetTypeFilling(ORDER_FILLING_IOC);
   else if((filling & SYMBOL_FILLING_FOK) != 0)
      g_ddg_trade.SetTypeFilling(ORDER_FILLING_FOK);
   else
      g_ddg_trade.SetTypeFilling(ORDER_FILLING_RETURN);

   bool tester = (MQLInfoInteger(MQL_TESTER) != 0);

   if(InpDDGuard_Reset)
   {
      GlobalVariableDel(g_ddg_gv + "_peak");
      GlobalVariableDel(g_ddg_gv + "_hit");
   }

   if(!tester && !InpDDGuard_Reset && GlobalVariableCheck(g_ddg_gv + "_peak"))
      g_ddg_peak = GlobalVariableGet(g_ddg_gv + "_peak");
   else
      g_ddg_peak = CMB_Equity();

   g_ddg_hit = false;
   if(!tester && GlobalVariableCheck(g_ddg_gv + "_hit") &&
      GlobalVariableGet(g_ddg_gv + "_hit") > 0.5)
      g_ddg_hit = true;

   if(InpDDGuard_Enable)
      PrintFormat("GUARD DD aktif | puncak equity=%.2f | batas=%.1f%% | closeAll=%s%s",
                  g_ddg_peak, InpDDGuard_MaxPct,
                  InpDDGuard_CloseAll ? "ON" : "OFF",
                  g_ddg_hit ? " | LATCH AKTIF (entry diblok)" : "");
}

void DDGuard_Tick()
{
   if(!InpDDGuard_Enable) return;

   bool tester = (MQLInfoInteger(MQL_TESTER) != 0);
   double eq = CMB_Equity();
   if(eq > g_ddg_peak)
   {
      g_ddg_peak = eq;
      if(!tester) GlobalVariableSet(g_ddg_gv + "_peak", g_ddg_peak);
   }

   if(g_ddg_hit)
   {
      // Kalau close pertama gagal (mis. requote/market tutup), coba lagi
      // berkala supaya posisi benar-benar habis.
      if(InpDDGuard_CloseAll && TimeCurrent() - g_ddg_lastCloseTry >= 30)
      {
         g_ddg_lastCloseTry = TimeCurrent();
         DDGuard_CloseAllPositions();
      }
      return;
   }
   if(g_ddg_peak <= 0.0 || InpDDGuard_MaxPct <= 0.0) return;

   double dd = (g_ddg_peak - eq) / g_ddg_peak * 100.0;
   if(dd >= InpDDGuard_MaxPct)
   {
      g_ddg_hit = true;
      if(!tester) GlobalVariableSet(g_ddg_gv + "_hit", 1.0);
      PrintFormat("GUARD DD: equity %.2f | DD %.2f%% >= %.1f%% -> stop entry baru%s",
                  eq, dd, InpDDGuard_MaxPct,
                  InpDDGuard_CloseAll ? " + tutup semua posisi EA" : "");
      if(InpDDGuard_CloseAll)
      {
         DDGuard_CloseAllPositions();
         g_ddg_lastCloseTry = TimeCurrent();
      }
   }
}

//+------------------------------------------------------------------+
//| [CAP] implementasi                                               |
//+------------------------------------------------------------------+
bool CAP_Allowed(const bool isBuy)
{
   if(InpDDGuard_Enable && g_ddg_hit) return false;   // guard DD akun aktif
   if(!InpCAP_Enable || InpCAP_MaxSameDir <= 0) return true;
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      long mg = PositionGetInteger(POSITION_MAGIC);
      if(mg != (long)InpTBO_MagicNumber && mg != (long)InpARB_MagicNumber &&
         mg != (long)InpGMP_MagicMOM && mg != (long)InpGMP_MagicDON && mg != (long)InpGMP_MagicRSI &&
         mg != (long)InpASB_MagicNumber && !DNV3_CountsInCAP(mg)) continue;
      ENUM_POSITION_TYPE pt = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      if((isBuy && pt == POSITION_TYPE_BUY) || (!isBuy && pt == POSITION_TYPE_SELL)) n++;
   }
   if(n >= InpCAP_MaxSameDir)
   {
      PrintFormat("CAP: %d posisi %s sudah terbuka (batas %d) -> entry ditolak", n, (isBuy ? "BUY" : "SELL"), InpCAP_MaxSameDir);
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
//| [DNV3] MODUL DONCHIAN H1 96 v3 (XAUUSDc)                         |
//|  Port dari EA_Gold_H1_Donchian96_v3: breakout Donchian 96 bar H1 |
//|  searah tren (EMA50/200 + slope), filter ADX, SL 1.5 ATR,        |
//|  time stop 16 bar, 1 posisi. Magic sendiri (default 770055).     |
//|                                                                  |
//|  INTEGRASI DENGAN MODUL LAIN:                                    |
//|  - Semua proteksi akun milik Combo (DDT global, guard DD akun,   |
//|    GMP harian/bulanan/kill) kini membaca EQUITY TANPA DONCHIAN   |
//|    (CMB_Equity = equity - P/L Donchian). Jadi floating/rugi      |
//|    Donchian tidak memotong lot atau mematikan modul Combo.       |
//|  - Donchian punya proteksi sendiri: DDT modul, batas rugi        |
//|    bulanan, kill switch DD modul.                                |
//|  - InpDNV3_CountInCAP: posisi Donchian ikut dihitung dalam batas |
//|    posisi searah (CAP) bagi entry modul Combo.                   |
//|  - InpDNV3_ObeyCAP: Donchian sendiri tunduk pada CAP/DD guard.   |
//+------------------------------------------------------------------+
input group "=== [DNV3] 0. Master ==="
input bool   InpDNV3_Enable        = true;     // Aktifkan modul Donchian
input long   InpDNV3_Magic         = 770055;   // Magic number Donchian
input double InpDNV3_RiskPercent   = 1.5;      // Risiko per trade (% saldo)
input double InpDNV3_FixedRiskMoney= 0.0;      // Risiko tetap (uang akun); >0 menggantikan persen
input double InpDNV3_MaxLot        = 5.0;      // Batas lot maksimum
input int    InpDNV3_MaxSpreadPts  = 0;        // Spread maks saat entry (points), 0 = nonaktif
input int    InpDNV3_MaxPositions  = 1;        // Maks posisi aktif modul ini
input bool   InpDNV3_AllowBuy      = true;     // Izinkan BUY
input bool   InpDNV3_AllowSell     = true;     // Izinkan SELL
input bool   InpDNV3_CountInCAP    = true;     // Posisi Donchian dihitung dalam CAP searah modul Combo
input bool   InpDNV3_ObeyCAP       = false;    // Donchian sendiri tunduk pada CAP & guard DD akun Combo
input bool   InpDNV3_UseNewsFilter = false;    // v3.9: Donchian ikut filter berita (false = sama seperti backtest Donchian lama)

input group "=== [DNV3] 1. Breakout & Filter ==="
input int    InpDNV3_DonchianBars  = 96;       // Jumlah bar Donchian (H1)
input bool   InpDNV3_UseTrend      = true;     // Pakai filter tren EMA
input int    InpDNV3_FastEMA       = 50;       // EMA cepat (H1)
input int    InpDNV3_SlowEMA       = 200;      // EMA lambat (H1)
input int    InpDNV3_SlopeBars     = 5;        // EMA cepat harus naik/turun dalam N bar
input bool   InpDNV3_UseADX        = true;     // Pakai filter ADX
input int    InpDNV3_ADX_Period    = 14;       // Periode ADX (H1)
input double InpDNV3_ADX_Min       = 20.0;     // ADX harus > ini

input group "=== [DNV3] 2. SL / Exit ==="
input int    InpDNV3_ATR_Period    = 14;       // Periode ATR (H1)
input double InpDNV3_SL_ATRMult    = 1.5;      // SL = x ATR
input int    InpDNV3_TimeStopBars  = 16;       // Tutup posisi setelah N bar H1 (0 = nonaktif)

input group "=== [DNV3] 3. Perbaikan v2 (0 = nonaktif) ==="
input int    InpDNV3_CooldownBars  = 6;        // Cooldown (bar H1) setelah time stop
input double InpDNV3_MaxExtATR     = 0.0;      // Skip jika |close - EMA cepat| > X*ATR
input double InpDNV3_BE_TriggerR   = 0.0;      // Break-even setelah profit >= X*jarak SL awal
input double InpDNV3_BE_LockR      = 0.05;     // SL break-even dikunci di +X*jarak SL awal
input int    InpDNV3_EntryStartHr  = 0;        // Entry boleh mulai jam ini (waktu server)
input int    InpDNV3_EntryEndHr    = 24;       // Entry boleh sampai sebelum jam ini

input group "=== [DNV3] 4. v3: TP & Partial Close (0 = nonaktif) ==="
input double InpDNV3_TP_R          = 0.0;      // Take Profit = X * jarak SL awal
input double InpDNV3_Partial_Pct   = 0.0;      // Tutup X% volume saat trigger
input double InpDNV3_Partial_TrigR = 1.0;      // Trigger partial: profit >= X * jarak SL awal
input bool   InpDNV3_Partial_MoveBE= true;     // Setelah partial, SL sisa ke break-even

input group "=== [DNV3] 5. Akhir Pekan (waktu server) ==="
input bool   InpDNV3_UseFridayRule = false;    // Tutup posisi & stop entry menjelang akhir pekan
input int    InpDNV3_FridayNoEntryHr = 19;     // Jumat: tidak entry baru mulai jam ini
input int    InpDNV3_FridayCloseHr = 21;       // Jumat: tutup semua posisi mulai jam ini

input group "=== [DNV3] 6. Proteksi modul Donchian (0 = nonaktif) ==="
input bool   InpDNV3_DDT_Enable    = true;     // Throttle lot saat DD modul (dari P/L modul sendiri)
input double InpDNV3_DDT_Thr1Pct   = 5.0;      // DD modul >= ini (% saldo) -> lot x Factor1
input double InpDNV3_DDT_Factor1   = 0.5;
input double InpDNV3_DDT_Thr2Pct   = 10.0;     // DD modul >= ini (% saldo) -> lot x Factor2
input double InpDNV3_DDT_Factor2   = 0.25;
input double InpDNV3_MonthlyLossPct= 8.0;      // Stop entry bulan ini jika P/L modul <= -X% saldo awal bulan
input double InpDNV3_KillDDPct     = 20.0;     // Kill switch: DD modul >= X% saldo -> tutup & stop entry (sampai EA restart)

//--- state modul Donchian
CTrade   g_dnv3_trade;
int      g_dnv3_hADX = INVALID_HANDLE, g_dnv3_hATR = INVALID_HANDLE;
int      g_dnv3_hEMAf = INVALID_HANDLE, g_dnv3_hEMAs = INVALID_HANDLE;
bool     g_dnv3_ready   = false;
datetime g_dnv3_lastBar = 0;
datetime g_dnv3_lastTSBar = 0;
ulong    g_dnv3_tk[];
double   g_dnv3_risk[];
bool     g_dnv3_pdone[];
bool     g_dnv3_bedone[];
double   g_dnv3_realized = 0.0;     // total P/L terealisasi modul (semua riwayat)
int      g_dnv3_sigCnt   = -1;      // tanda tangan posisi (untuk deteksi perubahan)
double   g_dnv3_sigVol   = -1.0;
double   g_dnv3_modPeak  = 0.0;     // puncak P/L modul (realized + floating)
double   g_dnv3_ddPct    = 0.0;     // DD modul saat ini (% saldo)
bool     g_dnv3_killed   = false;
int      g_dnv3_monKey   = 0;
double   g_dnv3_monStartBal = 0.0;

//+------------------------------------------------------------------+
bool DNV3_CountsInCAP(const long mg)
{
   return (InpDNV3_Enable && InpDNV3_CountInCAP && mg == InpDNV3_Magic);
}

// Total P/L terealisasi modul dari riwayat (profit + komisi + swap + fee)
void DNV3_RefreshRealized()
{
   if(!HistorySelect(0, TimeCurrent() + 60)) return;
   double sum = 0.0;
   int total = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0) continue;
      if((long)HistoryDealGetInteger(tk, DEAL_MAGIC) != InpDNV3_Magic) continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol) continue;
      long type = HistoryDealGetInteger(tk, DEAL_TYPE);
      if(type != DEAL_TYPE_BUY && type != DEAL_TYPE_SELL) continue;
      sum += HistoryDealGetDouble(tk, DEAL_COMMISSION) + HistoryDealGetDouble(tk, DEAL_SWAP)
           + HistoryDealGetDouble(tk, DEAL_FEE);
      if(HistoryDealGetInteger(tk, DEAL_ENTRY) != DEAL_ENTRY_IN)
         sum += HistoryDealGetDouble(tk, DEAL_PROFIT);
   }
   g_dnv3_realized = sum;
}

// Hitung floating modul; refresh realized jika posisi modul berubah.
// Aman dipanggil dari mana saja: seleksi posisi aktif dipulihkan.
void DNV3_Sync(double &fl)
{
   fl = 0.0;
   int cnt = 0; double vol = 0.0;
   ulong keep = 0;
   if(PositionsTotal() > 0) keep = (ulong)PositionGetInteger(POSITION_TICKET);
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpDNV3_Magic) continue;
      cnt++;
      vol += PositionGetDouble(POSITION_VOLUME);
      fl  += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
   }
   if(keep > 0) PositionSelectByTicket(keep);
   if(cnt != g_dnv3_sigCnt || MathAbs(vol - g_dnv3_sigVol) > 0.0000001)
   {
      DNV3_RefreshRealized();
      g_dnv3_sigCnt = cnt;
      g_dnv3_sigVol = vol;
   }
}

// Equity akun TANPA Donchian (dipakai semua proteksi Combo)
double CMB_Equity()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(!InpDNV3_Enable) return eq;
   double fl;
   DNV3_Sync(fl);
   return eq - fl - g_dnv3_realized;
}

// Saldo akun TANPA Donchian
double CMB_Balance()
{
   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   if(!InpDNV3_Enable) return bal;
   double fl;
   DNV3_Sync(fl);
   return bal - g_dnv3_realized;
}

//+------------------------------------------------------------------+
int DNV3_CountPositions()
{
   int c = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpDNV3_Magic) continue;
      c++;
   }
   return c;
}

int DNV3_FindReg(ulong tk)
{
   for(int i = ArraySize(g_dnv3_tk) - 1; i >= 0; i--)
      if(g_dnv3_tk[i] == tk) return i;
   return -1;
}

int DNV3_AddReg(ulong tk, double risk)
{
   int n = ArraySize(g_dnv3_tk);
   ArrayResize(g_dnv3_tk, n + 1);   ArrayResize(g_dnv3_risk, n + 1);
   ArrayResize(g_dnv3_pdone, n + 1); ArrayResize(g_dnv3_bedone, n + 1);
   g_dnv3_tk[n] = tk; g_dnv3_risk[n] = risk; g_dnv3_pdone[n] = false; g_dnv3_bedone[n] = false;
   return n;
}

void DNV3_CleanReg()
{
   for(int i = ArraySize(g_dnv3_tk) - 1; i >= 0; i--)
   {
      if(PositionSelectByTicket(g_dnv3_tk[i])) continue;
      int n = ArraySize(g_dnv3_tk);
      for(int j = i; j < n - 1; j++)
      {
         g_dnv3_tk[j] = g_dnv3_tk[j+1]; g_dnv3_risk[j] = g_dnv3_risk[j+1];
         g_dnv3_pdone[j] = g_dnv3_pdone[j+1]; g_dnv3_bedone[j] = g_dnv3_bedone[j+1];
      }
      ArrayResize(g_dnv3_tk, n - 1); ArrayResize(g_dnv3_risk, n - 1);
      ArrayResize(g_dnv3_pdone, n - 1); ArrayResize(g_dnv3_bedone, n - 1);
   }
}

int DNV3_MoveSLToBE(ulong tk, long type, double op, double risk, double curSL, double tp,
                    double bid, double ask, int digits, double minStop)
{
   if(type == POSITION_TYPE_BUY)
   {
      double nsl = NormalizeDouble(op + InpDNV3_BE_LockR * risk, digits);
      if(curSL >= nsl) return 2;
      if(bid - nsl <= minStop) return 0;
      return g_dnv3_trade.PositionModify(tk, nsl, tp) ? 1 : 0;
   }
   double nsl2 = NormalizeDouble(op - InpDNV3_BE_LockR * risk, digits);
   if(curSL > 0.0 && curSL <= nsl2) return 2;
   if(nsl2 - ask <= minStop) return 0;
   return g_dnv3_trade.PositionModify(tk, nsl2, tp) ? 1 : 0;
}

void DNV3_ManagePositions()
{
   bool needBE   = (InpDNV3_BE_TriggerR > 0.0);
   bool needPart = (InpDNV3_Partial_Pct > 0.0 && InpDNV3_Partial_TrigR > 0.0);
   if(!needBE && !needPart) return;
   if(PositionsTotal() == 0) return;

   int    digits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double minStop = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
   double step    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double bid     = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask     = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(step <= 0.0) return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpDNV3_Magic) continue;

      long   type = PositionGetInteger(POSITION_TYPE);
      double op   = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl   = PositionGetDouble(POSITION_SL);
      double tp   = PositionGetDouble(POSITION_TP);
      double vol  = PositionGetDouble(POSITION_VOLUME);

      int r = DNV3_FindReg(tk);
      if(r < 0)
      {
         if(sl <= 0.0) continue;
         double risk0 = MathAbs(op - sl);
         if(risk0 <= 0.0) continue;
         DNV3_AddReg(tk, risk0);
         continue;
      }
      double risk = g_dnv3_risk[r];
      double prof = (type == POSITION_TYPE_BUY) ? (bid - op) : (op - ask);

      if(needPart && !g_dnv3_pdone[r] && prof >= InpDNV3_Partial_TrigR * risk)
      {
         double cv = MathFloor(vol * InpDNV3_Partial_Pct / 100.0 / step) * step;
         if(cv >= minLot && vol - cv >= minLot)
         {
            if(g_dnv3_trade.PositionClosePartial(tk, NormalizeDouble(cv, 2))) g_dnv3_pdone[r] = true;
            else PrintFormat("DNV3 partial gagal: %d %s", g_dnv3_trade.ResultRetcode(), g_dnv3_trade.ResultRetcodeDescription());
         }
         else g_dnv3_pdone[r] = true;
      }

      if(!g_dnv3_bedone[r])
      {
         bool want = (needBE && prof >= InpDNV3_BE_TriggerR * risk) || (g_dnv3_pdone[r] && needPart && InpDNV3_Partial_MoveBE);
         if(want)
         {
            int res = DNV3_MoveSLToBE(tk, type, op, risk, sl, tp, bid, ask, digits, minStop);
            if(res == 1 || res == 2) g_dnv3_bedone[r] = true;
         }
      }
   }
}

void DNV3_CloseAll(const string why)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpDNV3_Magic) continue;
      if(!g_dnv3_trade.PositionClose(tk))
         PrintFormat("DNV3 close (%s) gagal: %d %s", why, g_dnv3_trade.ResultRetcode(), g_dnv3_trade.ResultRetcodeDescription());
   }
}

void DNV3_ManageExits()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   bool fridayClose = (InpDNV3_UseFridayRule && dt.day_of_week == 5 && dt.hour >= InpDNV3_FridayCloseHr);

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpDNV3_Magic) continue;

      if(fridayClose)
      {
         g_dnv3_trade.PositionClose(tk);
         continue;
      }
      if(InpDNV3_TimeStopBars > 0)
      {
         datetime pt = (datetime)PositionGetInteger(POSITION_TIME);
         int shift = iBarShift(_Symbol, PERIOD_H1, pt, false);
         if(shift >= InpDNV3_TimeStopBars)
         {
            if(g_dnv3_trade.PositionClose(tk))
               g_dnv3_lastTSBar = iTime(_Symbol, PERIOD_H1, 0);
            else PrintFormat("DNV3 time stop gagal: %d %s", g_dnv3_trade.ResultRetcode(), g_dnv3_trade.ResultRetcodeDescription());
         }
      }
   }
}

bool DNV3_ReadBuf(int handle, int shift, double &val)
{
   double b[];
   if(CopyBuffer(handle, 0, shift, 1, b) < 1) return false;
   val = b[0];
   return true;
}

double DNV3_DDTFactor()
{
   if(!InpDNV3_DDT_Enable) return 1.0;
   double f = 1.0;
   if(InpDNV3_DDT_Thr1Pct > 0.0 && g_dnv3_ddPct >= InpDNV3_DDT_Thr1Pct) f = InpDNV3_DDT_Factor1;
   if(InpDNV3_DDT_Thr2Pct > 0.0 && g_dnv3_ddPct >= InpDNV3_DDT_Thr2Pct) f = InpDNV3_DDT_Factor2;
   return f;
}

double DNV3_CalcLot(double slDist)
{
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double step     = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minLot   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(tickVal <= 0.0 || tickSize <= 0.0 || step <= 0.0 || slDist <= 0.0) return 0.0;

   double risk = (InpDNV3_FixedRiskMoney > 0.0) ? InpDNV3_FixedRiskMoney
                                                : AccountInfoDouble(ACCOUNT_BALANCE) * InpDNV3_RiskPercent / 100.0;
   risk *= DNV3_DDTFactor();
   double lossPerLot = slDist / tickSize * tickVal;
   if(lossPerLot <= 0.0) return 0.0;

   double lot = risk / lossPerLot;
   lot = MathFloor(lot / step) * step;
   lot = MathMin(lot, MathMin(maxLot, InpDNV3_MaxLot));
   if(lot < minLot) return 0.0;
   return NormalizeDouble(lot, 2);
}

// Update DD modul + kill switch; dipanggil tiap tick
void DNV3_Guards()
{
   MqlDateTime d;
   TimeToStruct(TimeCurrent(), d);
   int key = d.year * 100 + d.mon;
   if(key != g_dnv3_monKey)
   {
      g_dnv3_monKey = key;
      g_dnv3_monStartBal = AccountInfoDouble(ACCOUNT_BALANCE);
   }

   double fl;
   DNV3_Sync(fl);
   double pnl = g_dnv3_realized + fl;
   if(pnl > g_dnv3_modPeak) g_dnv3_modPeak = pnl;
   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   g_dnv3_ddPct = (bal > 0.0) ? (g_dnv3_modPeak - pnl) / bal * 100.0 : 0.0;

   if(!g_dnv3_killed && InpDNV3_KillDDPct > 0.0 && g_dnv3_ddPct >= InpDNV3_KillDDPct)
   {
      g_dnv3_killed = true;
      PrintFormat("DNV3 KILL SWITCH: DD modul %.2f%% >= %.1f%% -> tutup posisi & stop entry", g_dnv3_ddPct, InpDNV3_KillDDPct);
      DNV3_CloseAll("kill");
   }
}

bool DNV3_MonthlyBlocked()
{
   if(InpDNV3_MonthlyLossPct <= 0.0 || g_dnv3_monStartBal <= 0.0) return false;
   double fl;
   DNV3_Sync(fl);
   double pnl = ModuleRealizedPnL((ulong)InpDNV3_Magic, ModuleMonthStart(TimeCurrent())) + fl;
   return (pnl <= -(InpDNV3_MonthlyLossPct / 100.0) * g_dnv3_monStartBal);
}

//+------------------------------------------------------------------+
int DNV3_Init()
{
   if(!InpDNV3_Enable) return INIT_SUCCEEDED;

   if(InpDNV3_Magic == (long)InpTBO_MagicNumber || InpDNV3_Magic == (long)InpARB_MagicNumber ||
      InpDNV3_Magic == (long)InpASB_MagicNumber || InpDNV3_Magic == (long)InpGMP_MagicMOM ||
      InpDNV3_Magic == (long)InpGMP_MagicDON   || InpDNV3_Magic == (long)InpGMP_MagicRSI)
   {
      Print("ERROR: magic Donchian (DNV3) harus berbeda dari magic modul lain.");
      return INIT_PARAMETERS_INCORRECT;
   }
   ENUM_ACCOUNT_MARGIN_MODE mm = (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);
   if(mm != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
   {
      Print("ERROR: akun bukan HEDGING. Donchian & modul Combo akan saling netting.");
      return INIT_FAILED;
   }

   g_dnv3_hADX  = iADX(_Symbol, PERIOD_H1, InpDNV3_ADX_Period);
   g_dnv3_hATR  = iATR(_Symbol, PERIOD_H1, InpDNV3_ATR_Period);
   g_dnv3_hEMAf = iMA(_Symbol, PERIOD_H1, InpDNV3_FastEMA, 0, MODE_EMA, PRICE_CLOSE);
   g_dnv3_hEMAs = iMA(_Symbol, PERIOD_H1, InpDNV3_SlowEMA, 0, MODE_EMA, PRICE_CLOSE);
   if(g_dnv3_hADX == INVALID_HANDLE || g_dnv3_hATR == INVALID_HANDLE ||
      g_dnv3_hEMAf == INVALID_HANDLE || g_dnv3_hEMAs == INVALID_HANDLE)
   {
      Print("DNV3: gagal membuat handle indikator");
      return INIT_FAILED;
   }
   g_dnv3_trade.SetExpertMagicNumber(InpDNV3_Magic);
   g_dnv3_trade.SetDeviationInPoints(50);
   g_dnv3_trade.SetTypeFillingBySymbol(_Symbol);

   DNV3_RefreshRealized();
   g_dnv3_sigCnt = -1;
   g_dnv3_modPeak = g_dnv3_realized;
   g_dnv3_monKey = 0;
   g_dnv3_ready = true;
   return INIT_SUCCEEDED;
}

void DNV3_Deinit()
{
   if(g_dnv3_hADX  != INVALID_HANDLE) IndicatorRelease(g_dnv3_hADX);
   if(g_dnv3_hATR  != INVALID_HANDLE) IndicatorRelease(g_dnv3_hATR);
   if(g_dnv3_hEMAf != INVALID_HANDLE) IndicatorRelease(g_dnv3_hEMAf);
   if(g_dnv3_hEMAs != INVALID_HANDLE) IndicatorRelease(g_dnv3_hEMAs);
}

void DNV3_Tick()
{
   if(!InpDNV3_Enable || !g_dnv3_ready) return;

   DNV3_Guards();
   DNV3_ManagePositions();

   datetime barTime = iTime(_Symbol, PERIOD_H1, 0);
   if(barTime == 0 || barTime == g_dnv3_lastBar) return;
   g_dnv3_lastBar = barTime;
   DNV3_CleanReg();

   DNV3_ManageExits();
   if(g_dnv3_killed) return;

   int N = InpDNV3_DonchianBars;
   double cl[], hi[], lo[];
   ArraySetAsSeries(cl, true); ArraySetAsSeries(hi, true); ArraySetAsSeries(lo, true);
   if(CopyClose(_Symbol, PERIOD_H1, 1, 2, cl)     < 2)     return;
   if(CopyHigh (_Symbol, PERIOD_H1, 1, N + 2, hi) < N + 2) return;
   if(CopyLow  (_Symbol, PERIOD_H1, 1, N + 2, lo) < N + 2) return;

   double dh1 = -DBL_MAX, dl1 = DBL_MAX, dh2 = -DBL_MAX, dl2 = DBL_MAX;
   for(int k = 1; k <= N; k++)     { if(hi[k] > dh1) dh1 = hi[k]; if(lo[k] < dl1) dl1 = lo[k]; }
   for(int k = 2; k <= N + 1; k++) { if(hi[k] > dh2) dh2 = hi[k]; if(lo[k] < dl2) dl2 = lo[k]; }

   bool rawLong  = (cl[0] > dh1 && cl[1] <= dh2);
   bool rawShort = (cl[0] < dl1 && cl[1] >= dl2);
   if(!rawLong && !rawShort) return;

   double f1 = 0.0;
   if(!DNV3_ReadBuf(g_dnv3_hEMAf, 1, f1)) return;
   bool up = true, dn = true;
   if(InpDNV3_UseTrend)
   {
      double s1, fOld;
      if(!DNV3_ReadBuf(g_dnv3_hEMAs, 1, s1) || !DNV3_ReadBuf(g_dnv3_hEMAf, 1 + InpDNV3_SlopeBars, fOld)) return;
      up = (f1 > s1 && f1 > fOld);
      dn = (f1 < s1 && f1 < fOld);
   }
   bool longOk  = rawLong  && up && InpDNV3_AllowBuy;
   bool shortOk = rawShort && dn && InpDNV3_AllowSell;
   if(!longOk && !shortOk) return;

   double adx = 0.0, atr = 0.0;
   if(!DNV3_ReadBuf(g_dnv3_hADX, 1, adx)) return;
   if(!DNV3_ReadBuf(g_dnv3_hATR, 1, atr)) return;
   if(atr <= 0.0) return;
   if(InpDNV3_UseADX && adx <= InpDNV3_ADX_Min) return;

   if(DNV3_CountPositions() >= InpDNV3_MaxPositions) return;

   if(InpDNV3_CooldownBars > 0 && g_dnv3_lastTSBar > 0)
   {
      int since = iBarShift(_Symbol, PERIOD_H1, g_dnv3_lastTSBar, false);
      if(since >= 0 && since < InpDNV3_CooldownBars) return;
   }

   if(InpDNV3_MaxExtATR > 0.0 && MathAbs(cl[0] - f1) > InpDNV3_MaxExtATR * atr) return;

   MqlDateTime dtn;
   TimeToStruct(TimeCurrent(), dtn);
   if(InpDNV3_EntryStartHr > 0 || InpDNV3_EntryEndHr < 24)
   {
      if(dtn.hour < InpDNV3_EntryStartHr || dtn.hour >= InpDNV3_EntryEndHr) return;
   }
   if(InpDNV3_UseFridayRule)
   {
      if(dtn.day_of_week == 5 && dtn.hour >= InpDNV3_FridayNoEntryHr) return;
   }

   long spread = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(InpDNV3_MaxSpreadPts > 0 && spread > InpDNV3_MaxSpreadPts) return;

   // proteksi modul & integrasi Combo
   if(DNV3_MonthlyBlocked()) return;
   if(InpDNV3_ObeyCAP && !CAP_Allowed(longOk)) return;
   if(InpDNV3_UseNewsFilter && NEWS_IsBlocked(TimeCurrent())) return;

   int    digits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double slDist  = InpDNV3_SL_ATRMult * atr;
   double minStop = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
   if(slDist < minStop) return;
   double lot = DNV3_CalcLot(slDist);
   if(lot <= 0.0) return;

   bool ok = false;
   if(longOk)
   {
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double sl  = NormalizeDouble(ask - slDist, digits);
      double tp  = (InpDNV3_TP_R > 0.0) ? NormalizeDouble(ask + InpDNV3_TP_R * slDist, digits) : 0.0;
      ok = g_dnv3_trade.Buy(lot, _Symbol, ask, sl, tp, "H1D96v3 buy");
   }
   else if(shortOk)
   {
      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double sl  = NormalizeDouble(bid + slDist, digits);
      double tp  = (InpDNV3_TP_R > 0.0) ? NormalizeDouble(bid - InpDNV3_TP_R * slDist, digits) : 0.0;
      ok = g_dnv3_trade.Sell(lot, _Symbol, bid, sl, tp, "H1D96v3 sell");
   }
   if(!ok)
      PrintFormat("DNV3 order gagal: %d %s", g_dnv3_trade.ResultRetcode(), g_dnv3_trade.ResultRetcodeDescription());
}

//+------------------------------------------------------------------+
//| OnInit / OnDeinit / OnTick gabungan                              |
//+------------------------------------------------------------------+
int OnInit()
{
   DDT_Init();
   DDT_ModuleInit();
   DDGuard_Init();
   g_newsLive = (InpNews_UseLiveCalendar && !MQLInfoInteger(MQL_TESTER));
   if(InpNews_Enable && g_newsLive)
      NEWS_LiveRefresh(TimeTradeServer());
   else if(InpNews_Enable && !NEWS_Load())
   {
      Print("ERROR: filter berita aktif tetapi file kalender tidak bisa dipakai. EA tidak dijalankan agar tidak berjalan tanpa proteksi.");
      return INIT_FAILED;
   }
   if(!InpEnableTBO && !InpEnableARB && !InpASB_Enable && !InpGMP_Enable && !InpDNV3_Enable)
   {
      Print("ERROR: semua modul dimatikan. Aktifkan minimal satu.");
      return INIT_PARAMETERS_INCORRECT;
   }

   // v3.4: semua magic number modul harus unik
   if((InpEnableTBO && InpEnableARB && InpTBO_MagicNumber == InpARB_MagicNumber) ||
      (InpASB_Enable && InpEnableARB && InpASB_MagicNumber == InpARB_MagicNumber) ||
      (InpASB_Enable && InpEnableTBO && InpASB_MagicNumber == InpTBO_MagicNumber))
   {
      Print("ERROR: magic number TBO / ARB / ASB harus BERBEDA.");
      return INIT_PARAMETERS_INCORRECT;
   }

   if((InpEnableTBO && InpEnableARB) ||
      (InpDNV3_Enable && (InpEnableTBO || InpEnableARB || InpASB_Enable || InpGMP_Enable)))
   {
      ENUM_ACCOUNT_MARGIN_MODE mm = (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);
      if(mm != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
      {
         Print("ERROR: akun bukan HEDGING. Modul pada simbol yang sama akan saling netting. ",
               "Gunakan akun hedging, atau matikan modul lain.");
         return INIT_FAILED;
      }
   }

   if(InpEnableTBO)
   {
      int r = TBO_Init();
      if(r != INIT_SUCCEEDED) return r;
   }
   if(InpEnableARB)
   {
      int r = ARB_Init();
      if(r != INIT_SUCCEEDED) return r;
   }
   if(InpASB_Enable)
   {
      int r = ASB_Init();
      if(r != INIT_SUCCEEDED) return r;
   }

   if(InpGMP_Enable)
   {
      int rg = GMP_Init();
      if(rg != INIT_SUCCEEDED) return rg;
   }

   if(InpDNV3_Enable)
   {
      int rd = DNV3_Init();
      if(rd != INIT_SUCCEEDED) return rd;
   }

   DASH_Init();
   PrintFormat("COMBO EA v3.9 siap | NEWS=%s | DNV3=%s (%I64d) | TBO=%s (%I64u) | ARB=%s (%I64u) | ASB=%s (%I64u) | GMP=%s | Proteksi=%s | DDT=%s",
               InpNews_Enable ? "ON" : "OFF",
               InpDNV3_Enable ? "ON" : "OFF", InpDNV3_Magic,
               InpEnableTBO ? "ON" : "OFF", InpTBO_MagicNumber,
               InpEnableARB ? "ON" : "OFF", InpARB_MagicNumber,
               InpASB_Enable ? "ON" : "OFF", InpASB_MagicNumber,
               InpGMP_Enable ? "ON" : "OFF",
               InpGuardPerModule ? "PER MODUL" : "SELURUH AKUN",
               InpDDT_PerModule ? "PER MODUL" : "GLOBAL");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   DASH_Deinit();
   if(InpGMP_Enable) GMP_Deinit();
   TBO_Deinit();
   if(InpEnableARB) ARB_Deinit();
   if(InpASB_Enable) ASB_Deinit();
   if(InpDNV3_Enable) DNV3_Deinit();
}

void OnTick()
{
   DDGuard_Tick();
   if(InpDNV3_Enable) DNV3_Tick();
   if(InpEnableARB) ARB_Tick();
   if(InpEnableTBO) TBO_Tick();
   if(InpASB_Enable) ASB_Tick();
   if(InpGMP_Enable) GMP_Tick();
}
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| [v3.8] deposit / withdraw: skala ulang semua acuan equity        |
//| Catatan: transaksi saat EA tidak berjalan tidak terdeteksi.      |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request, const MqlTradeResult &result)
{
   DASH_OnTradeTransaction(trans);
   if(!InpCash_Adjust || trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(!HistoryDealSelect(trans.deal)) return;
   long type = HistoryDealGetInteger(trans.deal, DEAL_TYPE);
   if(type != DEAL_TYPE_BALANCE && type != DEAL_TYPE_CREDIT) return;

   double amount = HistoryDealGetDouble(trans.deal, DEAL_PROFIT);
   double eq     = CMB_Equity();   // v3.9: acuan equity Combo = tanpa P/L Donchian
   if(eq <= 0.0 || eq - amount <= 0.0) return;
   double k = eq / (eq - amount);   // persentase DD tetap sama

   g_ddg_peak         *= k;
   g_ddt_peak         *= k;
   g_tbo_monthStartEq *= k;
   g_arb_dayStartEq   *= k;
   g_arb_monStartEq   *= k;
   if(!InpGuardPerModule) g_arb_peakEq *= k;
   gmp_peakEq         *= k;
   gmp_dayStartEq     *= k;
   gmp_monStartEq     *= k;
   if(InpDNV3_Enable && g_dnv3_monStartBal > 0.0)
   {
      double balNow = AccountInfoDouble(ACCOUNT_BALANCE);
      if(balNow > 0.0 && balNow - amount > 0.0) g_dnv3_monStartBal *= balNow / (balNow - amount);
   }

   if(MQLInfoInteger(MQL_TESTER) == 0)
   {
      GlobalVariableSet(g_ddg_gv + "_peak", g_ddg_peak);
      GlobalVariableSet(g_ddt_gv + "peak", g_ddt_peak);
   }
   if(InpEnableARB && InpARB_UseRiskGuard) ARB_SaveState();
   if(InpGMP_Enable)
   {
      GMP_GVSet("peak", gmp_peakEq);
      GMP_GVSet("dayStart", gmp_dayStartEq);
      GMP_GVSet("monStart", gmp_monStartEq);
   }
   PrintFormat("CASHFLOW %.2f terdeteksi -> acuan equity diskalakan x%.4f", amount, k);
}

//+------------------------------------------------------------------+
//| [DASH] LAPORAN LIVE KE DASHBOARD BACKEND (tambahan v3.9 DNV3)    |
//|  Mengirim berkala: snapshot akun+posisi+guards+market ke          |
//|  POST /api/ingest/snapshot, trade tertutup ke                     |
//|  POST /api/ingest/trades, titik equity ke /api/ingest/equity.     |
//|  - Kirim via OnTimer (WebRequest menyblok; jangan di OnTick).     |
//|  - Nonaktif otomatis di strategy tester.                          |
//|  - Gagal kirim tidak mengganggu trading; ada retry ring-buffer.   |
//|  - Syarat MT5: aktifkan "Allow WebRequest for listed URL" dan     |
//|    tambahkan host persis (mis. http://localhost:3011) di           |
//|    Tools > Options > Expert Advisors.                             |
//+------------------------------------------------------------------+
input group "=== [DASH] LAPORAN LIVE KE DASHBOARD ==="
input bool   InpDash_Enable        = false;   // Aktifkan pengiriman data ke dashboard
input string InpDash_BaseUrl       = "http://localhost:3011/api/ingest"; // URL dasar endpoint ingest backend
input string InpDash_ApiKey        = "dev-ea-key-change-in-production";    // API key dashboard (header X-API-Key)
input string InpDash_Alias         = "";      // Alias akun (kosong = nomor login MT5)
input int    InpDash_IntervalSec   = 10;      // Interval kirim snapshot (detik; min 5)
input int    InpDash_EquitySec     = 60;       // Interval kirim titik equity (detik; 0 = off)
input int    InpDash_BackfillDays  = 30;       // Backfill histori trade N hari terakhir saat start (0 = off)
input int    InpDash_TimeoutMs     = 5000;     // Timeout WebRequest (ms)

#define DASH_PEND_MAX 64

long     g_dash_seq      = 0;
string   g_dash_alias    = "";
string   g_dash_gvSeq    = "";
datetime g_dash_lastEq   = 0;
datetime g_dash_lastWarn = 0;
int      g_dash_pendN    = 0;
string   g_dash_pendBody[DASH_PEND_MAX];

// true bila laporan aktif dan bukan di strategy tester
bool DASH_On()
{
   return (InpDash_Enable && MQLInfoInteger(MQL_TESTER) == 0);
}

// true bila magic milik modul EA ini
bool DASH_OurMagic(const long m)
{
   if(m == (long)InpTBO_MagicNumber) return true;
   if(m == (long)InpARB_MagicNumber) return true;
   if(m == (long)InpASB_MagicNumber) return true;
   if(m == InpGMP_MagicMOM || m == InpGMP_MagicDON || m == InpGMP_MagicRSI) return true;
   if(m == InpDNV3_Magic) return true;
   return false;
}

// waktu server -> ISO-8601 UTC ("YYYY-MM-DDTHH:MM:SSZ")
string DASH_Iso(const datetime srv)
{
   long off = (long)TimeTradeServer() - (long)TimeGMT();
   datetime u = (datetime)((long)srv - off);
   MqlDateTime dt;
   TimeToStruct(u, dt);
   return StringFormat("%04d-%02d-%02dT%02d:%02d:%02dZ",
                       dt.year, dt.mon, dt.day, dt.hour, dt.min, dt.sec);
}

// escape minimal untuk string di dalam JSON
string DASH_Esc(string s)
{
   StringReplace(s, "\\", "\\\\");
   StringReplace(s, "\"", "\\\"");
   StringReplace(s, "\n", " ");
   StringReplace(s, "\r", " ");
   return s;
}

// POST JSON ke path relatif baseUrl; true bila HTTP 200/201
bool DASH_Post(const string path, const string body)
{
   string url     = InpDash_BaseUrl + path;
   string headers = "Content-Type: application/json\r\nX-API-Key: " + InpDash_ApiKey;
   char data[], result[];
   string resultHeaders;
   int len = StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8);
   if(len > 0) ArrayResize(data, len - 1);
   ResetLastError();
   int code = WebRequest("POST", url, headers, InpDash_TimeoutMs, data, result, resultHeaders);
   if(code == 200 || code == 201) return true;

   datetime now = TimeCurrent();
   if(now - g_dash_lastWarn >= 300)
   {
      g_dash_lastWarn = now;
      if(code == -1)
         PrintFormat("[DASH] WebRequest gagal (error %d). Tambahkan '%s' ke Tools>Options>Expert Advisors>Allow WebRequest untuk URL tersebut.",
                     GetLastError(), url);
      else
         PrintFormat("[DASH] POST %s -> HTTP %d: %.180s",
                     path, code, CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8));
   }
   return false;
}

datetime DASH_DayStart(const datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   dt.hour = 0; dt.min = 0; dt.sec = 0;
   return StructToTime(dt);
}

// total P/L (realized sejak 'since' + floating) seluruh modul EA ini
double DASH_EaPnl(const datetime since)
{
   double s = 0.0;
   if(InpEnableTBO) s += ModuleRealizedPnL(InpTBO_MagicNumber, since) + ModuleFloatingPnL(InpTBO_MagicNumber);
   if(InpEnableARB) s += ModuleRealizedPnL(InpARB_MagicNumber, since) + ModuleFloatingPnL(InpARB_MagicNumber);
   if(InpASB_Enable) s += ModuleRealizedPnL(InpASB_MagicNumber, since) + ModuleFloatingPnL(InpASB_MagicNumber);
   if(InpGMP_Enable)
   {
      s += ModuleRealizedPnL((ulong)InpGMP_MagicMOM, since) + ModuleFloatingPnL((ulong)InpGMP_MagicMOM);
      s += ModuleRealizedPnL((ulong)InpGMP_MagicDON, since) + ModuleFloatingPnL((ulong)InpGMP_MagicDON);
      s += ModuleRealizedPnL((ulong)InpGMP_MagicRSI, since) + ModuleFloatingPnL((ulong)InpGMP_MagicRSI);
   }
   if(InpDNV3_Enable) s += ModuleRealizedPnL((ulong)InpDNV3_Magic, since) + ModuleFloatingPnL((ulong)InpDNV3_Magic);
   return s;
}

// kirim snapshot penuh (akun + guards + market + posisi)
void DASH_SendSnapshot()
{
   g_dash_seq++;
   if(MQLInfoInteger(MQL_TESTER) == 0) GlobalVariableSet(g_dash_gvSeq, (double)g_dash_seq);

   int    digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double bid    = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask    = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bal    = AccountInfoDouble(ACCOUNT_BALANCE);
   double eq     = AccountInfoDouble(ACCOUNT_EQUITY);

   int capBuy = 0, capSell = 0;
   string posJson = "";
   int total = PositionsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      long mg = PositionGetInteger(POSITION_MAGIC);
      if(!DASH_OurMagic(mg)) continue;
      long pt = PositionGetInteger(POSITION_TYPE);
      if(pt == POSITION_TYPE_BUY) capBuy++; else capSell++;

      double op = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl = PositionGetDouble(POSITION_SL);
      bool locked = (sl != 0.0) &&
                    ((pt == POSITION_TYPE_BUY && sl > op) || (pt == POSITION_TYPE_SELL && sl < op));

      posJson += StringFormat(
         "{\"ticket\":%I64u,\"magic\":%I64d,\"symbol\":\"%s\",\"type\":\"%s\",\"lot\":%s,"
         "\"open_time\":\"%s\",\"open_price\":%s,\"price_now\":%s,\"sl\":%s,\"tp\":%s,"
         "\"locked\":%s,\"profit\":%s,\"swap\":%s,\"commission\":0,\"comment\":\"%s\"},",
         tk, mg, _Symbol, (pt == POSITION_TYPE_BUY ? "BUY" : "SELL"),
         DoubleToString(PositionGetDouble(POSITION_VOLUME), 2),
         DASH_Iso((datetime)PositionGetInteger(POSITION_TIME)),
         DoubleToString(op, digits),
         DoubleToString(PositionGetDouble(POSITION_PRICE_CURRENT), digits),
         DoubleToString(sl, digits),
         DoubleToString(PositionGetDouble(POSITION_TP), digits),
         (locked ? "true" : "false"),
         DoubleToString(PositionGetDouble(POSITION_PROFIT), 2),
         DoubleToString(PositionGetDouble(POSITION_SWAP), 2),
         DASH_Esc(PositionGetString(POSITION_COMMENT)));
   }
   int posLen = StringLen(posJson);
   if(posLen > 0) posJson = StringSubstr(posJson, 0, posLen - 1); // buang koma terakhir

   // guards: state proteksi yang sudah ada di EA ini
   double peak = MathMax(g_ddt_peak, g_ddg_peak);
   double ddPct = (peak > 0.0) ? (peak - DDT_Value()) / peak * 100.0 : 0.0;
   double balSafe = (bal > 0.0) ? bal : 1.0;
   double dlp = DASH_EaPnl(DASH_DayStart(TimeCurrent()))      / balSafe * 100.0;
   double mlp = DASH_EaPnl(ModuleMonthStart(TimeCurrent()))   / balSafe * 100.0;

   string body = StringFormat(
      "{\"seq\":%I64d,\"sent_at\":\"%s\","
      "\"account\":{\"alias\":\"%s\",\"currency\":\"%s\",\"symbol\":\"%s\","
      "\"balance\":%s,\"equity\":%s,\"margin\":%s,\"free_margin\":%s,"
      "\"margin_level\":%s,\"peak_balance\":%s,\"ea_version\":\"3.9\"},"
      "\"guards\":{\"ddt_enabled\":%s,\"ddt_factor\":%s,\"ddt_dd_pct\":%s,"
      "\"cap_max_same_dir\":%d,\"cap_buy_open\":%d,\"cap_sell_open\":%d,"
      "\"daily_loss_pct\":%s,\"monthly_loss_pct\":%s,\"kill_switch\":%s},"
      "\"market\":{\"bid\":%s,\"ask\":%s,\"spread_points\":%s},"
      "\"positions\":[%s]}",
      g_dash_seq, DASH_Iso(TimeCurrent()),
      g_dash_alias, AccountInfoString(ACCOUNT_CURRENCY), _Symbol,
      DoubleToString(bal, 2), DoubleToString(eq, 2),
      DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN), 2),
      DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_FREE), 2),
      DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_LEVEL), 2),
      DoubleToString(peak, 2),
      (InpDDT_Enable ? "true" : "false"),
      DoubleToString(g_ddt_lastF, 2),
      DoubleToString(ddPct, 2),
      InpCAP_MaxSameDir, capBuy, capSell,
      DoubleToString(dlp, 2), DoubleToString(mlp, 2),
      (g_ddg_hit ? "true" : "false"),
      DoubleToString(bid, digits), DoubleToString(ask, digits),
      DoubleToString((ask - bid) / _Point, 0),
      posJson);

   DASH_Post("/snapshot", body);
}

// kirim satu titik equity utk seri drawdown backend
void DASH_SendEquity()
{
   string body = StringFormat(
      "{\"alias\":\"%s\",\"points\":[{\"t\":\"%s\",\"balance\":%s,\"equity\":%s}]}",
      g_dash_alias, DASH_Iso(TimeCurrent()),
      DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2),
      DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY), 2));
   DASH_Post("/equity", body);
}

// alasan close deal -> label backend
string DASH_Reason(const long reason)
{
   if(reason == DEAL_REASON_SL)     return "sl";
   if(reason == DEAL_REASON_TP)     return "tp";
   if(reason == DEAL_REASON_SO)     return "stopout";
   if(reason == DEAL_REASON_EXPERT) return "ea";
   return "manual";
}

// simpan trade tertutup ke backend; jika gagal, antrikan (ring buffer)
void DASH_PushTrade(const string tradeFrag)
{
   string body = "{\"alias\":\"" + g_dash_alias + "\",\"trades\":[" + tradeFrag + "]}";
   if(DASH_Post("/trades", body)) return;
   if(g_dash_pendN < DASH_PEND_MAX)
      g_dash_pendBody[g_dash_pendN++] = tradeFrag;
}

// ulangi kirim antrian trade yang gagal (maks 25 per timer)
void DASH_FlushPending()
{
   if(g_dash_pendN <= 0) return;
   string batch = "";
   int taken = 0, sent = 0, removed = 0;
   for(int i = 0; i < g_dash_pendN && taken < 25; i++)
   {
      if(batch != "") batch += ",";
      batch += g_dash_pendBody[i];
      taken++;
      if(taken % 25 == 0)
      {
         if(DASH_Post("/trades", "{\"alias\":\"" + g_dash_alias + "\",\"trades\":[" + batch + "]}"))
            removed = i + 1;
         batch = "";
      }
   }
   if(batch != "")
   {
      if(DASH_Post("/trades", "{\"alias\":\"" + g_dash_alias + "\",\"trades\":[" + batch + "]}"))
         removed = g_dash_pendN;
   }
   if(removed > 0)
   {
      for(int j = removed; j < g_dash_pendN; j++)
         g_dash_pendBody[j - removed] = g_dash_pendBody[j];
      g_dash_pendN -= removed;
   }
}

// fragment JSON satu trade tertutup (data open diambil dari deal IN posisi)
string DASH_TradeFrag(const ulong posId, const long mg,
                      const string otype, const double olot,
                      const datetime otime, const double oprice, const double osl,
                      const string ocomment,
                      const datetime ctime, const double cprice,
                      const double profit, const double comm, const double sw,
                      const string reason, const double balAfter)
{
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   return StringFormat(
      "{\"position_id\":%I64u,\"magic\":%I64d,\"symbol\":\"%s\",\"type\":\"%s\",\"lot\":%s,"
      "\"open_time\":\"%s\",\"close_time\":\"%s\",\"open_price\":%s,\"close_price\":%s,"
      "\"sl_initial\":%s,\"profit\":%s,\"commission\":%s,\"swap\":%s,"
      "\"comment\":\"%s\",\"close_reason\":\"%s\",\"balance_after\":%s}",
      posId, mg, _Symbol, otype,
      DoubleToString(olot, 2),
      DASH_Iso(otime), DASH_Iso(ctime),
      DoubleToString(oprice, digits), DoubleToString(cprice, digits),
      DoubleToString(osl, digits),
      DoubleToString(profit, 2), DoubleToString(comm, 2), DoubleToString(sw, 2),
      DASH_Esc(ocomment), reason,
      DoubleToString(balAfter, 2));
}

// dipanggil dari OnTradeTransaction milik EA
void DASH_OnTradeTransaction(const MqlTradeTransaction &trans)
{
   if(!DASH_On()) return;
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(!HistoryDealSelect(trans.deal)) return;

   long mg = HistoryDealGetInteger(trans.deal, DEAL_MAGIC);
   if(!DASH_OurMagic(mg)) return;
   long entry = HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_OUT_BY) return;

   ulong posId = (ulong)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID);

   string otype = "BUY", ocomment = "";
   datetime otime = 0;
   double oprice = 0.0, osl = 0.0, olot = 0.0;
   if(HistorySelectByPosition(posId))
   {
      int n = HistoryDealsTotal();
      for(int i = 0; i < n; i++)
      {
         ulong dtk = HistoryDealGetTicket(i);
         if(dtk == 0) continue;
         if(HistoryDealGetInteger(dtk, DEAL_ENTRY) != DEAL_ENTRY_IN) continue;
         otime    = (datetime)HistoryDealGetInteger(dtk, DEAL_TIME);
         oprice   = HistoryDealGetDouble(dtk, DEAL_PRICE);
         olot     = HistoryDealGetDouble(dtk, DEAL_VOLUME);
         osl      = HistoryDealGetDouble(dtk, DEAL_SL);
         ocomment = HistoryDealGetString(dtk, DEAL_COMMENT);
         otype    = (HistoryDealGetInteger(dtk, DEAL_TYPE) == DEAL_TYPE_BUY) ? "BUY" : "SELL";
         break;
      }
   }

   double profit = HistoryDealGetDouble(trans.deal, DEAL_PROFIT)
                 + HistoryDealGetDouble(trans.deal, DEAL_SWAP)
                 + HistoryDealGetDouble(trans.deal, DEAL_COMMISSION)
                 + HistoryDealGetDouble(trans.deal, DEAL_FEE);
   double comm   = HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);
   double sw      = HistoryDealGetDouble(trans.deal, DEAL_SWAP);
   datetime ctime = (datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME);
   double   cprice = HistoryDealGetDouble(trans.deal, DEAL_PRICE);
   string   reason = DASH_Reason(HistoryDealGetInteger(trans.deal, DEAL_REASON));

   string frag = DASH_TradeFrag(posId, mg, otype, olot, otime, oprice, osl, ocomment,
                                ctime, cprice, profit, comm, sw, reason,
                                AccountInfoDouble(ACCOUNT_BALANCE));
   DASH_PushTrade(frag);
}

// kirim ulang histori trade tertutup N hari terakhir (dedupe di sisi backend)
void DASH_Backfill()
{
   if(InpDash_BackfillDays <= 0) return;
   datetime from = TimeCurrent() - (datetime)(InpDash_BackfillDays * 86400);
   if(!HistorySelect(from, TimeCurrent() + 60)) return;

   ulong    ids[];
   double   prof[], openP[], closeP[], sl0[], lot[], comm[], swap[];
   datetime openT[], closeT[];
   long     mgs[];
   string   reasons[];
   int cnt = 0;

   int n = HistoryDealsTotal();
   for(int i = 0; i < n; i++)
   {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0) continue;
      long e = HistoryDealGetInteger(tk, DEAL_ENTRY);
      if(e != DEAL_ENTRY_OUT && e != DEAL_ENTRY_OUT_BY) continue;
      long mg = HistoryDealGetInteger(tk, DEAL_MAGIC);
      if(!DASH_OurMagic(mg)) continue;

      ulong   pid  = (ulong)HistoryDealGetInteger(tk, DEAL_POSITION_ID);
      double  pr   = HistoryDealGetDouble(tk, DEAL_PROFIT)
                   + HistoryDealGetDouble(tk, DEAL_SWAP)
                   + HistoryDealGetDouble(tk, DEAL_COMMISSION)
                   + HistoryDealGetDouble(tk, DEAL_FEE);
      datetime ct  = (datetime)HistoryDealGetInteger(tk, DEAL_TIME);
      double   cp   = HistoryDealGetDouble(tk, DEAL_PRICE);
      string   rs   = DASH_Reason(HistoryDealGetInteger(tk, DEAL_REASON));

      int idx = -1;
      for(int j = 0; j < cnt; j++) { if(ids[j] == pid) { idx = j; break; } }
      if(idx < 0)
      {
         idx = cnt; cnt++;
         ArrayResize(ids, cnt);   ArrayResize(prof, cnt); ArrayResize(openP, cnt);
         ArrayResize(closeP, cnt); ArrayResize(sl0, cnt); ArrayResize(lot, cnt);
         ArrayResize(comm, cnt);  ArrayResize(swap, cnt);
         ArrayResize(openT, cnt); ArrayResize(closeT, cnt);
         ArrayResize(mgs, cnt);   ArrayResize(reasons, cnt);
         ids[idx] = pid; prof[idx] = 0.0; openT[idx] = 0; openP[idx] = 0.0;
         closeP[idx] = cp; sl0[idx] = 0.0; lot[idx] = 0.0; comm[idx] = 0.0;
         swap[idx] = 0.0; closeT[idx] = ct; mgs[idx] = mg; reasons[idx] = rs;
      }
      prof[idx]  += pr;
      comm[idx]  += HistoryDealGetDouble(tk, DEAL_COMMISSION);
      swap[idx]  += HistoryDealGetDouble(tk, DEAL_SWAP);
      if(ct > closeT[idx]) { closeT[idx] = ct; closeP[idx] = cp; reasons[idx] = rs; }
   }

   string batch = "";
   int sent = 0;
   for(int j = 0; j < cnt; j++)
   {
      string otype = "BUY", ocomment = "";
      double olot = 0.0, oprice = 0.0, osl = 0.0;
      datetime otime = 0;
      if(HistorySelectByPosition(ids[j]))
      {
         int m = HistoryDealsTotal();
         for(int k = 0; k < m; k++)
         {
            ulong dtk = HistoryDealGetTicket(k);
            if(dtk == 0) continue;
            if(HistoryDealGetInteger(dtk, DEAL_ENTRY) != DEAL_ENTRY_IN) continue;
            otime    = (datetime)HistoryDealGetInteger(dtk, DEAL_TIME);
            oprice   = HistoryDealGetDouble(dtk, DEAL_PRICE);
            olot     = HistoryDealGetDouble(dtk, DEAL_VOLUME);
            osl      = HistoryDealGetDouble(dtk, DEAL_SL);
            ocomment = HistoryDealGetString(dtk, DEAL_COMMENT);
            otype    = (HistoryDealGetInteger(dtk, DEAL_TYPE) == DEAL_TYPE_BUY) ? "BUY" : "SELL";
            break;
         }
      }
      string frag = DASH_TradeFrag(ids[j], mgs[j], otype, olot, otime, oprice, osl, ocomment,
                                   closeT[j], closeP[j], prof[j], comm[j], swap[j],
                                   reasons[j], AccountInfoDouble(ACCOUNT_BALANCE));
      if(batch != "") batch += ",";
      batch += frag;
      sent++;
      if(sent % 25 == 0)
      {
         DASH_Post("/trades", "{\"alias\":\"" + g_dash_alias + "\",\"trades\":[" + batch + "]}");
         batch = "";
      }
   }
   if(batch != "")
      DASH_Post("/trades", "{\"alias\":\"" + g_dash_alias + "\",\"trades\":[" + batch + "]}");

   PrintFormat("[DASH] Backfill selesai: %d posisi tertutup (<= %d hari) dikirim/dilewati (dedupe di backend).",
               cnt, InpDash_BackfillDays);
}

void DASH_Init()
{
   if(!InpDash_Enable) return;
   if(MQLInfoInteger(MQL_TESTER) != 0)
   {
      Print("[DASH] Strategy tester terdeteksi: laporan dashboard dimatikan.");
      return;
   }
   g_dash_alias = (StringLen(InpDash_Alias) > 0)
                  ? InpDash_Alias
                  : IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN));
   g_dash_gvSeq  = StringFormat("DASHSEQ_%I64d", AccountInfoInteger(ACCOUNT_LOGIN));
   g_dash_seq    = (long)GlobalVariableGet(g_dash_gvSeq);
   g_dash_lastEq = 0;
   g_dash_pendN  = 0;
   int iv = (InpDash_IntervalSec < 5) ? 5 : InpDash_IntervalSec;
   EventSetTimer(iv);
   DASH_Backfill();
   PrintFormat("[DASH] Aktif -> %s | alias=%s | interval=%ds | equity=%ds | backfill=%d hari",
               InpDash_BaseUrl, g_dash_alias, iv, InpDash_EquitySec, InpDash_BackfillDays);
}

void DASH_Deinit()
{
   EventKillTimer();
}

void OnTimer()
{
   if(!DASH_On()) return;
   DASH_SendSnapshot();
   if(InpDash_EquitySec > 0 && TimeCurrent() - g_dash_lastEq >= InpDash_EquitySec)
   {
      g_dash_lastEq = TimeCurrent();
      DASH_SendEquity();
   }
   DASH_FlushPending();
}
