//+------------------------------------------------------------------+
//|                                               trendtimeframe.mq5 |
//|                                  Copyright 2026, Gadun / Tabrani |
//|     Metode GT (H4, H1, M30 -> M15) + Pending Stop Flip Engine    |
//+------------------------------------------------------------------+
#property copyright "Copyright 2026, Gadun / Tabrani"
#property link      ""
#property version   "6.00"
#property strict

#include <Trade\Trade.mqh>

//--- Enumerasi Definisi GT per Timeframe
enum ENUM_GT_CONDITION
  {
   GT_SINGLE_CLOSED = 0, // 1 Kotak Terakhir Close Searah (Close[1] > Open[1])
   GT_ACTIVE_BAR    = 1, // Kotak Berjalan / Realtime (Close[0] > Open[0])
   GT_DOUBLE_CLOSED = 2  // 2 Kotak Berurutan Close Searah (Shift 1 & 2)
  };

//--- Enumerasi Perhitungan Lot Flip
enum ENUM_FLIP_LOT_MODE
  {
   FLIP_MULTIPLIER     = 0, // Kelipatan Tetap (LastLot * Multiplier)
   FLIP_EXACT_RECOVERY = 1  // Kalkulasi Presisi (Tutup Semua Loss + Net TP)
  };

//--- Input Parameters
input group "=== 1. Pengaturan Sinyal GT (H4, H1, M30 -> M15) ==="
input ENUM_GT_CONDITION  InpGTCondition     = GT_SINGLE_CLOSED; // Kriteria Kotak GT (H4, H1, M30)
input bool               InpCheckM15Too     = false;            // Wajibkan Kotak M15[1] Ikut Searah?
input int                InpMinBodyPoints   = 1;                // Minimal Tinggi Kotak/Body (Points)

input group "=== 2. Target TP, SL & Pending Stop Flip Martingale ==="
input double             InpBaseLot         = 0.01;             // Lot Awal (Base Lot)
input double             InpTPMoney         = 5.0;              // Target Net Profit TP ($ USD)
input double             InpSLMoney         = 5.0;              // Batas Rugi SL per Step ($ USD)
input bool               InpUseFlipMarti    = true;             // Aktifkan Pending Stop Flip di Garis SL
input ENUM_FLIP_LOT_MODE InpFlipLotMode     = FLIP_MULTIPLIER;  // Metode Hitung Lot Flip
input double             InpLotMultiplier   = 2.0;              // Pengali Lot (Jika Mode Kelipatan)
input int                InpMaxFlipStep     = 8;                // Maksimal Step Flip Beruntun (0 = Unlimited)
input double             InpMaxLot          = 10.0;             // Batas Maksimal Lot per Order

input group "=== 3. Filter & Identitas EA ==="
input int                InpMaxSpreadPoints = 50;               // Maksimal Spread Entry Awal (Points)
input ulong              InpMagicNumber     = 261206;           // Magic Number EA
input string             InpTradeComment    = "GT_StopFlip";    // Komentar Order

//--- Global Variables
CTrade   trade;
datetime lastM15BarTime   = 0;

//--- State Siklus Flip Martingale
int      flipStepCount    = 0;
double   currentCycleLot  = 0.0;
double   cumulativeLoss   = 0.0;
ulong    lastProcessedDeal= 0;

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagicNumber);
   trade.SetDeviationInPoints(50);

   if(InpBaseLot <= 0 || InpTPMoney <= 0 || InpSLMoney <= 0)
     {
      Print("Error: BaseLot, TPMoney, dan SLMoney harus > 0.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   currentCycleLot = NormalizeLot(InpBaseLot);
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
   // 1. Pastikan setiap posisi aktif memiliki Pending Stop lawan arah tepat di harga SL-nya
   SyncPendingStopAtSL();

   // 2. Cek pergantian candle M15 (menit 00, 15, 30, 45)
   datetime currentM15Time = iTime(_Symbol, PERIOD_M15, 0);
   int gtSignal = GetGTAlignmentSignal();
   UpdateDashboard(gtSignal);

   if(currentM15Time == 0 || currentM15Time == lastM15BarTime)
      return;

   lastM15BarTime = currentM15Time;

   // 3. Entry awal hanya jika tidak ada posisi aktif maupun pending order tersisa
   if(!HasActivePosition() && !HasActivePendingOrder())
     {
      if(gtSignal == 0)
         return;

      if(SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) > InpMaxSpreadPoints)
        {
         Print("Sinyal GT valid, namun Spread melebihi batas.");
         return;
        }

      ResetCycle();
      ExecuteInitialOrder(gtSignal, currentCycleLot);
     }
  }

//+------------------------------------------------------------------+
//| Event-Driven: Bersihkan Pending Order Saat TP Tercapai           |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD)
      return;

   ulong dealTicket = trans.deal;
   if(dealTicket == 0 || dealTicket == lastProcessedDeal)
      return;

   if(!HistoryDealSelect(dealTicket))
     {
      HistorySelect(TimeCurrent() - 86400, TimeCurrent() + 86400);
      if(!HistoryDealSelect(dealTicket))
         return;
     }

   if(HistoryDealGetString(dealTicket, DEAL_SYMBOL) != _Symbol)
      return;
   if(HistoryDealGetInteger(dealTicket, DEAL_MAGIC) != InpMagicNumber)
      return;

   long dealEntry = HistoryDealGetInteger(dealTicket, DEAL_ENTRY);

   // Saat Pending Stop terpicu menjadi posisi aktif (DEAL_ENTRY_IN)
   if(dealEntry == DEAL_ENTRY_IN)
     {
      lastProcessedDeal = dealTicket;
      double dealVol = HistoryDealGetDouble(dealTicket, DEAL_VOLUME);
      if(dealVol > InpBaseLot)
        {
         flipStepCount++;
         currentCycleLot = dealVol;
         PrintFormat("[PENDING-FLIP] Pending Stop aktif menjadi posisi Step #%d (Lot %.2f).", flipStepCount, dealVol);
        }
      return;
     }

   // Saat posisi ditutup (DEAL_ENTRY_OUT)
   if(dealEntry == DEAL_ENTRY_OUT || dealEntry == DEAL_ENTRY_OUT_BY)
     {
      lastProcessedDeal = dealTicket;
      double dealProfit = HistoryDealGetDouble(dealTicket, DEAL_PROFIT) +
                          HistoryDealGetDouble(dealTicket, DEAL_SWAP) +
                          HistoryDealGetDouble(dealTicket, DEAL_COMMISSION);

      if(dealProfit >= 0.0)
        {
         // Kena TP -> Hapus semua Pending Stop yang masih menggantung & reset siklus
         DeleteAllPendingOrders();
         PrintFormat("[PENDING-FLIP] TP Tercapai (+%.2f USD). Semua Pending Stop dihapus, siklus reset.", dealProfit);
         ResetCycle();
        }
      else
        {
         // Kena SL -> Catat kerugian kumulatif (Pending Stop di harga SL sudah otomatis aktif)
         cumulativeLoss += MathAbs(dealProfit);
         PrintFormat("[PENDING-FLIP] SL Terkena (%.2f USD) | Total Loss Siklus: %.2f USD.", dealProfit, cumulativeLoss);
        }
     }
  }

//+------------------------------------------------------------------+
//| Sinkronisasi Pending Stop (Buy Stop / Sell Stop) di Garis SL     |
//+------------------------------------------------------------------+
void SyncPendingStopAtSL()
  {
   ulong  posTicket = 0;
   int    posDir    = 0;
   double posVol    = 0.0;
   double posSL     = 0.0;

   // Cari posisi aktif milik EA
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket > 0 && PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagicNumber)
        {
         posTicket = ticket;
         posDir    = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
         posVol    = PositionGetDouble(POSITION_VOLUME);
         posSL     = PositionGetDouble(POSITION_SL);
         break;
        }
     }

   // Jika tidak ada posisi aktif, pastikan tidak ada Pending Stop yatim yang tertinggal
   if(posTicket == 0)
     {
      if(HasActivePendingOrder())
        {
         // Tunggu sepersekian detik jika pending baru saja terpicu menjadi posisi
         Sleep(50);
         if(!HasActivePosition())
            DeleteAllPendingOrders();
        }
      return;
     }

   if(!InpUseFlipMarti || posSL <= 0)
      return;

   // Cek apakah batas maksimal step Flip sudah tercapai
   if(InpMaxFlipStep > 0 && flipStepCount >= InpMaxFlipStep)
      return;

   // Jika Pending Stop lawan arah sudah terpasang di server broker, tidak perlu pasang lagi
   if(HasActivePendingOrder())
      return;

   // Hitung arah & lot untuk Pending Stop berikutnya di titik SL
   int    nextDir = -posDir;
   double nextLot = CalculateNextFlipLot(posVol);

   PlaceFlipStopOrder(nextDir, nextLot, posSL);
  }

//+------------------------------------------------------------------+
//| Eksekusi Order Awal dengan Hard SL & TP                          |
//+------------------------------------------------------------------+
bool ExecuteInitialOrder(int dir, double lot)
  {
   SetAutoFillingMode();

   int    digits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double stopLvl = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(_Symbol, SYMBOL_POINT);

   double slDist  = MoneyToPriceDistance(InpSLMoney, lot);
   double tpDist  = MoneyToPriceDistance(InpTPMoney, lot);

   if(slDist < stopLvl && stopLvl > 0)
      slDist = stopLvl;
   if(tpDist < stopLvl && stopLvl > 0)
      tpDist = stopLvl;

   string comment = StringFormat("%s_S0", InpTradeComment);

   for(int attempt = 0; attempt < 5; attempt++)
     {
      double price = (dir == 1) ? SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double sl = (dir == 1) ? NormalizeDouble(price - slDist, digits) : NormalizeDouble(price + slDist, digits);
      double tp = (dir == 1) ? NormalizeDouble(price + tpDist, digits) : NormalizeDouble(price - tpDist, digits);

      bool res = (dir == 1)
                 ? trade.Buy(lot, _Symbol, price, sl, tp, comment)
                 : trade.Sell(lot, _Symbol, price, sl, tp, comment);

      if(res && (trade.ResultRetcode() == TRADE_RETCODE_DONE || trade.ResultRetcode() == TRADE_RETCODE_PLACED))
        {
         // Langsung pasang Pending Stop di garis SL saat ini juga
         if(InpUseFlipMarti && (InpMaxFlipStep == 0 || flipStepCount < InpMaxFlipStep))
           {
            double nextLot = CalculateNextFlipLot(lot);
            PlaceFlipStopOrder(-dir, nextLot, sl);
           }
         return true;
        }
      Sleep(30);
     }

   Print("Gagal membuka order awal: ", trade.ResultRetcodeDescription());
   return false;
  }

//+------------------------------------------------------------------+
//| Memasang Pending Order (BUY STOP / SELL STOP) Tepat di Garis SL  |
//+------------------------------------------------------------------+
bool PlaceFlipStopOrder(int stopDir, double lot, double triggerPrice)
  {
   SetAutoFillingMode();

   int    digits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double stopLvl = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double point   = SymbolInfoDouble(_Symbol, SYMBOL_POINT);

   double moneyForTP = (InpFlipLotMode == FLIP_EXACT_RECOVERY)
                       ? (cumulativeLoss + InpSLMoney + InpTPMoney)
                       : InpTPMoney;

   double slDist = MoneyToPriceDistance(InpSLMoney, lot);
   double tpDist = MoneyToPriceDistance(moneyForTP, lot);

   if(slDist < stopLvl && stopLvl > 0)
      slDist = stopLvl;
   if(tpDist < stopLvl && stopLvl > 0)
      tpDist = stopLvl;

   double entryPrice = NormalizeDouble(triggerPrice, digits);

   // Validasi jarak minimal stop level broker terhadap harga pasar saat ini
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   if(stopDir == 1 && entryPrice <= ask + stopLvl)
      entryPrice = NormalizeDouble(ask + stopLvl + point, digits);
   if(stopDir == -1 && entryPrice >= bid - stopLvl)
      entryPrice = NormalizeDouble(bid - stopLvl - point, digits);

   double sl = (stopDir == 1) ? NormalizeDouble(entryPrice - slDist, digits) : NormalizeDouble(entryPrice + slDist, digits);
   double tp = (stopDir == 1) ? NormalizeDouble(entryPrice + tpDist, digits) : NormalizeDouble(entryPrice - tpDist, digits);

   string comment = StringFormat("%s_S%d", InpTradeComment, flipStepCount + 1);

   for(int attempt = 0; attempt < 5; attempt++)
     {
      bool res = (stopDir == 1)
                 ? trade.BuyStop(lot, entryPrice, _Symbol, sl, tp, ORDER_TIME_GTC, 0, comment)
                 : trade.SellStop(lot, entryPrice, _Symbol, sl, tp, ORDER_TIME_GTC, 0, comment);

      if(res && (trade.ResultRetcode() == TRADE_RETCODE_DONE || trade.ResultRetcode() == TRADE_RETCODE_PLACED))
        {
         PrintFormat("[PENDING-FLIP] Terpasang %s Lot %.2f di harga SL %.5f (SL: %.5f | TP: %.5f)",
                     (stopDir == 1 ? "BUY STOP" : "SELL STOP"), lot, entryPrice, sl, tp);
         return true;
        }
      Sleep(30);
     }

   Print("Gagal pasang Pending Stop Flip: ", trade.ResultRetcodeDescription());
   return false;
  }

//+------------------------------------------------------------------+
//| Menghitung Ukuran Lot Flip Berikutnya                            |
//+------------------------------------------------------------------+
double CalculateNextFlipLot(double currentVol)
  {
   if(InpFlipLotMode == FLIP_MULTIPLIER)
      return NormalizeLot(currentVol * InpLotMultiplier);

   double projectedLoss = cumulativeLoss + InpSLMoney;
   double ratio         = (projectedLoss + InpTPMoney) / InpTPMoney;
   double nextLot       = NormalizeLot(InpBaseLot * ratio);

   if(nextLot <= currentVol)
      nextLot = NormalizeLot(currentVol * InpLotMultiplier);

   return nextLot;
  }

//+------------------------------------------------------------------+
//| Konversi Nominal Uang ($ USD) ke Jarak Harga Presisi             |
//+------------------------------------------------------------------+
double MoneyToPriceDistance(double moneyUSD, double lot)
  {
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);

   if(tickValue <= 0 || tickSize <= 0 || lot <= 0)
      return 0.0;

   double ticksNeeded = moneyUSD / (tickValue * lot);
   return ticksNeeded * tickSize;
  }

//+------------------------------------------------------------------+
//| Mengecek Arah GT pada 1 Timeframe                                |
//+------------------------------------------------------------------+
int CheckTFDirection(ENUM_TIMEFRAMES tf)
  {
   double minBody = InpMinBodyPoints * SymbolInfoDouble(_Symbol, SYMBOL_POINT);

   if(InpGTCondition == GT_SINGLE_CLOSED)
     {
      double o1 = iOpen(_Symbol, tf, 1);
      double c1 = iClose(_Symbol, tf, 1);
      if(o1 <= 0 || c1 <= 0)
         return 0;

      if((c1 - o1) >= minBody)
         return 1;
      if((o1 - c1) >= minBody)
         return -1;
     }
   else if(InpGTCondition == GT_ACTIVE_BAR)
     {
      double o0 = iOpen(_Symbol, tf, 0);
      double c0 = iClose(_Symbol, tf, 0);
      if(o0 <= 0 || c0 <= 0)
         return 0;

      if((c0 - o0) >= minBody)
         return 1;
      if((o0 - c0) >= minBody)
         return -1;
     }
   else if(InpGTCondition == GT_DOUBLE_CLOSED)
     {
      double o1 = iOpen(_Symbol, tf, 1);
      double c1 = iClose(_Symbol, tf, 1);
      double o2 = iOpen(_Symbol, tf, 2);
      double c2 = iClose(_Symbol, tf, 2);
      if(o1 <= 0 || c1 <= 0 || o2 <= 0 || c2 <= 0)
         return 0;

      if((c1 - o1) >= minBody && (c2 - o2) >= minBody && c1 > c2)
         return 1;
      if((o1 - c1) >= minBody && (o2 - c2) >= minBody && c1 < c2)
         return -1;
     }

   return 0;
  }

//+------------------------------------------------------------------+
//| Mengecek Konfluensi H4, H1, dan M30 (serta M15 jika diaktifkan)  |
//+------------------------------------------------------------------+
int GetGTAlignmentSignal()
  {
   int dirH4  = CheckTFDirection(PERIOD_H4);
   int dirH1  = CheckTFDirection(PERIOD_H1);
   int dirM30 = CheckTFDirection(PERIOD_M30);

   if(dirH4 == 0 || dirH1 == 0 || dirM30 == 0)
      return 0;

   if(dirH4 == dirH1 && dirH1 == dirM30)
     {
      if(InpCheckM15Too)
        {
         int dirM15 = CheckTFDirection(PERIOD_M15);
         if(dirM15 != dirH4)
            return 0;
        }
      return dirH4;
     }

   return 0;
  }

//+------------------------------------------------------------------+
//| Helper Manajemen Order & Posisi                                  |
//+------------------------------------------------------------------+
void SetAutoFillingMode()
  {
   uint filling = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((filling & SYMBOL_FILLING_FOK) == SYMBOL_FILLING_FOK)
      trade.SetTypeFilling(ORDER_FILLING_FOK);
   else if((filling & SYMBOL_FILLING_IOC) == SYMBOL_FILLING_IOC)
      trade.SetTypeFilling(ORDER_FILLING_IOC);
   else
      trade.SetTypeFilling(ORDER_FILLING_RETURN);
  }

bool HasActivePosition()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket > 0 && PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagicNumber)
         return true;
     }
   return false;
  }

bool HasActivePendingOrder()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong ticket = OrderGetTicket(i);
      if(ticket > 0 && OrderGetString(ORDER_SYMBOL) == _Symbol && OrderGetInteger(ORDER_MAGIC) == InpMagicNumber)
         return true;
     }
   return false;
  }

void DeleteAllPendingOrders()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong ticket = OrderGetTicket(i);
      if(ticket > 0 && OrderGetString(ORDER_SYMBOL) == _Symbol && OrderGetInteger(ORDER_MAGIC) == InpMagicNumber)
         trade.OrderDelete(ticket);
     }
  }

void ResetCycle()
  {
   flipStepCount   = 0;
   cumulativeLoss  = 0.0;
   currentCycleLot = NormalizeLot(InpBaseLot);
  }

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
//| Dashboard Status di Sudut Kiri Atas Chart                        |
//+------------------------------------------------------------------+
string DirToText(int dir)
  {
   if(dir == 1)
      return "GT NAIK (HIJAU)";
   if(dir == -1)
      return "GT TURUN (MERAH)";
   return "NETRAL";
  }

void UpdateDashboard(int gtSignal)
  {
   int dH4  = CheckTFDirection(PERIOD_H4);
   int dH1  = CheckTFDirection(PERIOD_H1);
   int dM30 = CheckTFDirection(PERIOD_M30);
   int dM15 = CheckTFDirection(PERIOD_M15);

   string sigText = "MENUNGGU H4 + H1 + M30 SEARAH";
   if(gtSignal == 1)
      sigText = "SIAP BUY DI M15 BERIKUTNYA";
   else if(gtSignal == -1)
      sigText = "SIAP SELL DI M15 BERIKUTNYA";

   string info = StringFormat(
      "=== GT MTF (H4 + H1 + M30 -> M15) + PENDING STOP FLIP ===\n"
      "H4  : %s\n"
      "H1  : %s\n"
      "M30 : %s\n"
      "M15 : %s (Trigger Eksekusi)\n"
      "----------------------------------------------------------\n"
      "Status Sinyal : %s\n"
      "Target TP/SL  : +$%.2f / -$%.2f\n"
      "Siklus Flip   : Step #%d | Lot Aktif: %.2f | Pending: %s",
      DirToText(dH4), DirToText(dH1), DirToText(dM30), DirToText(dM15),
      sigText,
      InpTPMoney, InpSLMoney,
      flipStepCount, currentCycleLot,
      (HasActivePendingOrder() ? "TERPASANG DI SL" : "TIDAK ADA")
   );
   Comment(info);
  }
//+------------------------------------------------------------------+
