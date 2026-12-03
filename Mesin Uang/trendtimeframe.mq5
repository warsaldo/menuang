//+------------------------------------------------------------------+
//|                                               trendtimeframe.mq5 |
//|                                  Copyright 2026, Gadun / Tabrani |
//|                                       Metode GT (Grafik Tabrani) |
//+------------------------------------------------------------------+
#property copyright "Copyright 2026, Gadun / Tabrani"
#property link      ""
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

//--- Enumerasi Mode & Opsi
enum ENUM_LOT_MODE
  {
   MODE_FIXED_LAYER     = 0, // Layering Biasa (Fixed Lot)
   MODE_MARTINGALE_TRAD = 1, // Martingale Tradisional (Searah Sinyal Baru)
   MODE_FLIP_MARTINGALE = 2  // Flip Martingale (Balik Arah Saat Sinyal Berlawanan)
  };

enum ENUM_TP_MODE
  {
   TP_MONEY   = 0, // Total Profit dalam Uang (Account Currency)
   TP_PERCENT = 1, // Total Profit dalam Persen Balance (%)
   TP_POINTS  = 2  // Total Akumulasi Profit dalam Points
  };

//--- Input Parameters
input group "=== 1. Manajemen Modal & Lot ==="
input ENUM_LOT_MODE InpLotMode         = MODE_MARTINGALE_TRAD; // Mode Eksekusi & Layering
input double        InpBaseLot         = 0.01;                 // Lot Awal (Base Lot)
input double        InpLotMultiplier   = 2.0;                  // Pengali Lot (Martingale / Flip)
input double        InpMaxLot          = 5.0;                  // Batas Maksimal Lot per Order
input int           InpMaxOrders       = 10;                   // Maksimal Total Layer / Posisi Aktif

input group "=== 2. Target Profit & Proteksi Risiko ==="
input ENUM_TP_MODE  InpBasketTPMode    = TP_MONEY;             // Tipe Basket Take Profit
input double        InpBasketTPValue   = 10.0;                 // Nilai Target Basket TP (Uang / % / Points)
input double        InpIndividualSL    = 0.0;                  // Stop Loss per Posisi (Points, 0 = Nonaktif)
input bool          InpUseMaxDDStop    = true;                 // Aktifkan Cut Loss Max Drawdown (%)
input double        InpMaxDDPercent    = 20.0;                 // Batas Max Drawdown (% dari Balance)

input group "=== 3. Filter & Identitas EA ==="
input ENUM_TIMEFRAMES InpTriggerTF     = PERIOD_M15;           // Timeframe Eksekusi Candle Baru
input int           InpMinStepPoints   = 0;                    // Jarak Min antar Layer (Points, 0 = Bebas)
input int           InpMaxSpreadPoints = 50;                   // Maksimal Spread Diizinkan (Points)
input ulong         InpMagicNumber     = 261203;               // Magic Number EA
input string        InpTradeComment    = "GT_TrendTF";         // Komentar Order

//--- Global Variables
CTrade   trade;
datetime lastBarTime = 0;

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagicNumber);
   trade.SetDeviationInPoints(30);
   trade.SetTypeFilling(ORDER_FILLING_FOK);

   if(InpBaseLot <= 0 || InpMaxOrders <= 0)
     {
      Print("Error: BaseLot dan MaxOrders harus lebih dari 0.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   Comment("");
  }

//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
  {
   // 1. Cek Proteksi Max Drawdown & Basket Take Profit pada setiap tick
   CheckRiskAndBasketTP();

   // 2. Cek apakah terbentuk candle baru pada Timeframe Trigger (default M15)
   datetime currentBarTime = iTime(_Symbol, InpTriggerTF, 0);
   if(currentBarTime == lastBarTime)
      return;

   // 3. Evaluasi Sinyal GT (H4, H1, M30, M15 Close[1] vs Open[1])
   int signal = GetGTSignal();
   if(signal == 0)
     {
      lastBarTime = currentBarTime;
      UpdateDashboard(0);
      return;
     }

   // 4. Validasi Spread
   long currentSpread = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(currentSpread > InpMaxSpreadPoints)
     {
      PrintFormat("Sinyal GT terdeteksi (%d), namun Spread (%d) melebihi batas (%d).", signal, currentSpread, InpMaxSpreadPoints);
      return;
     }

   // 5. Eksekusi Logika Order (Entry Awal, Layering, Martingale, atau Flip)
   ProcessExecution(signal);

   lastBarTime = currentBarTime;
   UpdateDashboard(signal);
  }

//+------------------------------------------------------------------+
//| Membaca Arah Candle Shift 1 di H4, H1, M30, dan M15               |
//| Return: 1 = Semua Naik (Buy), -1 = Semua Turun (Sell), 0 = Netral|
//+------------------------------------------------------------------+
int GetGTSignal()
  {
   ENUM_TIMEFRAMES tfs[4] = {PERIOD_H4, PERIOD_H1, PERIOD_M30, PERIOD_M15};
   int bullCount = 0;
   int bearCount = 0;

   for(int i = 0; i < 4; i++)
     {
      double open1  = iOpen(_Symbol, tfs[i], 1);
      double close1 = iClose(_Symbol, tfs[i], 1);

      if(open1 <= 0 || close1 <= 0)
         return 0; // Data history belum siap

      if(close1 > open1)
         bullCount++;
      else if(close1 < open1)
         bearCount++;
     }

   if(bullCount == 4)
      return 1;  // H4, H1, M30, M15 semua NAIK
   if(bearCount == 4)
      return -1; // H4, H1, M30, M15 semua TURUN

   return 0;
  }

//+------------------------------------------------------------------+
//| Menghitung Jumlah Posisi Aktif, Lot Terakhir, dan Arah Posisi    |
//+------------------------------------------------------------------+
void GetPositionStats(int &totalOrders, int &currentDir, double &lastLot, double &lastOpenPrice, double &totalProfitMoney, double &totalProfitPoints)
  {
   totalOrders       = 0;
   currentDir        = 0;
   lastLot           = 0.0;
   lastOpenPrice     = 0.0;
   totalProfitMoney  = 0.0;
   totalProfitPoints = 0.0;
   ulong latestTicket = 0;

   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket <= 0)
         continue;

      if(PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagicNumber)
        {
         totalOrders++;
         long type     = PositionGetInteger(POSITION_TYPE);
         double vol    = PositionGetDouble(POSITION_VOLUME);
         double openPr = PositionGetDouble(POSITION_PRICE_OPEN);
         double curPr  = PositionGetDouble(POSITION_PRICE_CURRENT);
         double profit = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);

         totalProfitMoney += profit;

         if(type == POSITION_TYPE_BUY)
           {
            currentDir = 1;
            totalProfitPoints += (curPr - openPr) / point;
           }
         else if(type == POSITION_TYPE_SELL)
           {
            currentDir = -1;
            totalProfitPoints += (openPr - curPr) / point;
           }

         if(ticket > latestTicket)
           {
            latestTicket  = ticket;
            lastLot       = vol;
            lastOpenPrice = openPr;
           }
        }
     }
  }

//+------------------------------------------------------------------+
//| Memproses Entry Baru, Layering Searah, atau Flip Martingale      |
//+------------------------------------------------------------------+
void ProcessExecution(int signal)
  {
   int totalOrders = 0, currentDir = 0;
   double lastLot = 0.0, lastOpenPrice = 0.0, totalProfitMoney = 0.0, totalProfitPoints = 0.0;
   GetPositionStats(totalOrders, currentDir, lastLot, lastOpenPrice, totalProfitMoney, totalProfitPoints);

   // KASUS 1: Belum ada posisi terbuka -> Buka posisi pertama dengan BaseLot
   if(totalOrders == 0)
     {
      OpenOrder(signal, NormalizeLot(InpBaseLot));
      return;
     }

   // KASUS 2: Sinyal baru SEARAH dengan posisi yang sedang berjalan
   if(signal == currentDir)
     {
      if(totalOrders >= InpMaxOrders)
         return;

      if(InpMinStepPoints > 0)
        {
         double currentPrice = (signal == 1) ? SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID);
         double distPoints   = MathAbs(currentPrice - lastOpenPrice) / SymbolInfoDouble(_Symbol, SYMBOL_POINT);
         if(distPoints < InpMinStepPoints)
            return;
        }

      double nextLot = InpBaseLot;
      if(InpLotMode == MODE_MARTINGALE_TRAD)
         nextLot = lastLot * InpLotMultiplier;
      else if(InpLotMode == MODE_FIXED_LAYER || InpLotMode == MODE_FLIP_MARTINGALE)
         nextLot = InpBaseLot;

      OpenOrder(signal, NormalizeLot(nextLot));
      return;
     }

   // KASUS 3: Sinyal baru BERLAWANAN arah dengan posisi yang sedang berjalan
   if(signal != currentDir)
     {
      if(InpLotMode == MODE_FLIP_MARTINGALE)
        {
         CloseAllPositions();
         double flipLot = lastLot * InpLotMultiplier;
         OpenOrder(signal, NormalizeLot(flipLot));
        }
     }
  }

//+------------------------------------------------------------------+
//| Eksekusi Order Buy / Sell                                        |
//+------------------------------------------------------------------+
void OpenOrder(int dir, double lot)
  {
   double price = 0.0, sl = 0.0;
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   int digits   = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);

   if(dir == 1)
     {
      price = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      if(InpIndividualSL > 0)
         sl = NormalizeDouble(price - InpIndividualSL * point, digits);

      if(!trade.Buy(lot, _Symbol, price, sl, 0, InpTradeComment))
         Print("Gagal Buy: ", trade.ResultRetcodeDescription());
     }
   else if(dir == -1)
     {
      price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      if(InpIndividualSL > 0)
         sl = NormalizeDouble(price + InpIndividualSL * point, digits);

      if(!trade.Sell(lot, _Symbol, price, sl, 0, InpTradeComment))
         Print("Gagal Sell: ", trade.ResultRetcodeDescription());
     }
  }

//+------------------------------------------------------------------+
//| Cek Basket Take Profit & Proteksi Drawdown pada Setiap Tick      |
//+------------------------------------------------------------------+
void CheckRiskAndBasketTP()
  {
   int totalOrders = 0, currentDir = 0;
   double lastLot = 0.0, lastOpenPrice = 0.0, totalProfitMoney = 0.0, totalProfitPoints = 0.0;
   GetPositionStats(totalOrders, currentDir, lastLot, lastOpenPrice, totalProfitMoney, totalProfitPoints);

   if(totalOrders == 0)
      return;

   double balance = AccountInfoDouble(ACCOUNT_BALANCE);

   // 1. Cek Max Drawdown Stop
   if(InpUseMaxDDStop && balance > 0)
     {
      double maxLossAllowed = -(balance * (InpMaxDDPercent / 100.0));
      if(totalProfitMoney <= maxLossAllowed)
        {
         PrintFormat("MAX DRAWDOWN TERCAPAI (%.2f <= %.2f). Menutup semua posisi!", totalProfitMoney, maxLossAllowed);
         CloseAllPositions();
         return;
        }
     }

   // 2. Cek Basket Take Profit
   bool tpReached = false;
   if(InpBasketTPMode == TP_MONEY)
     {
      if(totalProfitMoney >= InpBasketTPValue)
         tpReached = true;
     }
   else if(InpBasketTPMode == TP_PERCENT && balance > 0)
     {
      double targetMoney = balance * (InpBasketTPValue / 100.0);
      if(totalProfitMoney >= targetMoney)
         tpReached = true;
     }
   else if(InpBasketTPMode == TP_POINTS)
     {
      if(totalProfitPoints >= InpBasketTPValue)
         tpReached = true;
     }

   if(tpReached)
     {
      PrintFormat("BASKET TP TERCAPAI! Profit: %.2f | Points: %.1f. Menutup semua posisi.", totalProfitMoney, totalProfitPoints);
      CloseAllPositions();
     }
  }

//+------------------------------------------------------------------+
//| Menutup Semua Posisi Aktif Milik EA Ini                          |
//+------------------------------------------------------------------+
void CloseAllPositions()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket <= 0)
         continue;

      if(PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagicNumber)
        {
         trade.PositionClose(ticket);
        }
     }
  }

//+------------------------------------------------------------------+
//| Normalisasi Ukuran Lot Sesuai Spesifikasi Broker                 |
//+------------------------------------------------------------------+
double NormalizeLot(double lot)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = MathMin(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX), InpMaxLot);
   double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   lot = MathFloor(lot / lotStep) * lotStep;
   if(lot < minLot)
      lot = minLot;
   if(lot > maxLot)
      lot = maxLot;

   return NormalizeDouble(lot, 2);
  }

//+------------------------------------------------------------------+
//| Menampilkan Status Live pada Chart                               |
//+------------------------------------------------------------------+
void UpdateDashboard(int lastSignal)
  {
   string h4  = (iClose(_Symbol, PERIOD_H4, 1)  > iOpen(_Symbol, PERIOD_H4, 1))  ? "NAIK" : "TURUN";
   string h1  = (iClose(_Symbol, PERIOD_H1, 1)  > iOpen(_Symbol, PERIOD_H1, 1))  ? "NAIK" : "TURUN";
   string m30 = (iClose(_Symbol, PERIOD_M30, 1) > iOpen(_Symbol, PERIOD_M30, 1)) ? "NAIK" : "TURUN";
   string m15 = (iClose(_Symbol, PERIOD_M15, 1) > iOpen(_Symbol, PERIOD_M15, 1)) ? "NAIK" : "TURUN";

   int totalOrders = 0, currentDir = 0;
   double lastLot = 0.0, lastOpenPrice = 0.0, totalProfitMoney = 0.0, totalProfitPoints = 0.0;
   GetPositionStats(totalOrders, currentDir, lastLot, lastOpenPrice, totalProfitMoney, totalProfitPoints);

   string info = StringFormat(
      "=== GT TREND TIMEFRAME EA ===\n"
      "Status TF (Shift 1): H4 [%s] | H1 [%s] | M30 [%s] | M15 [%s]\n"
      "Mode Eksekusi      : %s\n"
      "Total Layer Aktif  : %d / %d\n"
      "Floating Profit    : %.2f (%.1f pts)",
      h4, h1, m30, m15,
      EnumToString(InpLotMode),
      totalOrders, InpMaxOrders,
      totalProfitMoney, totalProfitPoints
   );
   Comment(info);
  }
//+------------------------------------------------------------------+
