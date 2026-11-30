/* SQL Server 2014; read-only. Two inclusive first-of-month parameters.
   USD amounts normalized per detail before aggregation. CurrencyRateList identifies
   source currency: no semicolon = IDR; otherwise read the second token.
   Ignore the first token and the stored numeric rate. Currency_ID is informational.
   Historical rates use
   SO_Date (calendar date), company_id, status=1. USD unchanged; IDR->USD;
   other currency->IDR->USD. Invalid/ambiguous rates flag CurrencyErrorRows;
   the updated controller MUST reject any such rows before display or export. */
/* P/O grouping: Account_ID + production year/month + trimmed P/O.
   Blank P/O stays separate by SO. First SO date and latest due date displayed.
   SO_Number is a representative identifier; SOCount and date counts are diagnostics.
   Shipment matching remains at SO/item/dimension grain. */
;WITH Months AS (
    SELECT CAST(? AS date) AS PeriodStart
    UNION ALL
    SELECT DATEADD(month, 1, PeriodStart)
    FROM Months WHERE PeriodStart < CAST(? AS date)
), ScopedHeaders AS (
    SELECT H.SO_Number, H.Production_year, H.Production_month,
           H.Account_ID, H.Company_ID, H.SO_Date, H.Due_date, H.PO_NumCustomer,
           H.Currency_ID, UPPER(LTRIM(RTRIM(ISNULL(H.CurrencyRateList, '')))) AS RateList
    FROM dbo.TAccSO_Header AS H
    WHERE H.Production_month BETWEEN 1 AND 12
      AND EXISTS (SELECT 1 FROM Months AS C
                  WHERE YEAR(C.PeriodStart) = H.Production_year
                    AND MONTH(C.PeriodStart) = H.Production_month)
      AND H.Company_ID = 2
      AND H.ItemCategoryType = 'FG'
      AND ISNULL(H.IsNotActive, 0) = 0
      AND H.Approval_Status = 3
      AND H.isExport = 1
      AND UPPER(LTRIM(ISNULL(H.PO_NumCustomer, ''))) NOT LIKE 'SG%'
      AND UPPER(LTRIM(ISNULL(H.PO_NumCustomer, ''))) NOT LIKE 'GS%'
      AND EXISTS (SELECT 1 FROM dbo.TAccount AS A WHERE A.Account_ID = H.Account_ID)
      AND EXISTS (SELECT 1 FROM dbo.TAccSO_Detail AS D WHERE D.SO_Number = H.SO_Number
                  AND (D.Item_Code LIKE 'AG%' OR D.Item_Code LIKE 'EG%'))
), CurrencySource AS (
    SELECT H.*,
           CASE WHEN P.SeparatorPosition = 0 THEN 'IDR'
                WHEN SUBSTRING(S.SecondPart,4,1) = '|'
                 AND LEFT(S.SecondPart,3) NOT LIKE '%[^A-Z]%'
                THEN LEFT(S.SecondPart,3)
                ELSE NULL
           END AS SourceCurrency
    FROM ScopedHeaders AS H
    CROSS APPLY (SELECT CHARINDEX(';',H.RateList) AS SeparatorPosition) AS P
    CROSS APPLY (SELECT LTRIM(SUBSTRING(H.RateList,P.SeparatorPosition+1,200)) AS SecondPart) AS S
), Rates AS (
    SELECT H.*, R1.MatchCount AS SourceRateCount, R1.Rate AS SourceRate,
           R2.MatchCount AS USDRateCount, R2.Rate AS USDRate
    FROM CurrencySource AS H
    OUTER APPLY (
        SELECT COUNT_BIG(*) AS MatchCount, MAX(C.scale) AS Rate
        FROM dbo.TCurrencyConverter AS C
        WHERE H.SourceCurrency NOT IN ('IDR','USD')
          AND C.currency_id_1 = H.SourceCurrency AND C.currency_id_2 = 'IDR'
          AND C.company_id = H.Company_ID AND C.status = 1
          AND CAST(H.SO_Date AS date) BETWEEN CAST(C.start_date AS date) AND CAST(C.end_date AS date)
    ) AS R1
    OUTER APPLY (
        SELECT COUNT_BIG(*) AS MatchCount, MAX(C.scale) AS Rate
        FROM dbo.TCurrencyConverter AS C
        WHERE H.SourceCurrency <> 'USD'
          AND C.currency_id_1 = 'IDR' AND C.currency_id_2 = 'USD'
          AND C.company_id = H.Company_ID AND C.status = 1
          AND CAST(H.SO_Date AS date) BETWEEN CAST(C.start_date AS date) AND CAST(C.end_date AS date)
    ) AS R2
), Conversion AS (
    SELECT H.*,
           CASE
             WHEN H.SourceCurrency IS NULL THEN NULL
             WHEN H.SourceCurrency = 'USD' THEN CAST(1 AS decimal(24,16))
             WHEN H.USDRateCount <> 1 OR H.USDRate IS NULL OR H.USDRate <= 0 THEN NULL
             WHEN H.SourceCurrency = 'IDR' THEN CAST(H.USDRate AS decimal(24,16))
             WHEN H.SourceRateCount = 1 AND H.SourceRate > 0
               THEN CAST(H.SourceRate * H.USDRate AS decimal(24,16))
             ELSE NULL
           END AS USDMultiplier
    FROM Rates AS H
), NormalizedOrders AS (
    SELECT H.SO_Number, H.Production_year, H.Production_month, H.Account_ID,
           H.SO_Date, H.Due_date, H.PO_NumCustomer,
           D.Item_Code, D.Dimension_ID, UPPER(LEFT(D.Item_Code,2)) AS GuitarType,
           CAST(D.Qty AS decimal(19,4)) AS OrderQty,
           CAST(CAST(D.TotalPrice AS decimal(19,4)) * H.USDMultiplier AS decimal(28,4)) AS OrderAmt,
           CAST(CASE WHEN H.USDMultiplier IS NULL THEN 1 ELSE 0 END AS bigint) AS CurrencyErrorRows
    FROM Conversion AS H
    INNER JOIN dbo.TAccSO_Detail AS D ON D.SO_Number = H.SO_Number
    WHERE D.Item_Code LIKE 'AG%' OR D.Item_Code LIKE 'EG%'
), OrderKeys AS (
    SELECT SO_Number, Production_year, Production_month, Item_Code, Dimension_ID, GuitarType,
           SUM(OrderQty) AS OrderQty, SUM(OrderAmt) AS OrderAmt,
           COUNT_BIG(*) AS DetailRows, SUM(CurrencyErrorRows) AS CurrencyErrorRows
    FROM NormalizedOrders
    GROUP BY SO_Number, Production_year, Production_month, Item_Code, Dimension_ID, GuitarType
), ShipmentKeys AS (
    SELECT S.SO_Number, S.Item_Code, S.Dimension_ID,
           SUM(CAST(S.Qty AS decimal(19,4))) AS DeliveredQty
    FROM dbo.TAccSN_Item AS S
    INNER JOIN dbo.TAccSN_Header AS SH ON SH.SN_Number = S.SN_Number
    WHERE ISNULL(SH.isVoid,0) = 0 AND SH.Approval_Status = 3
      AND EXISTS (SELECT 1 FROM OrderKeys AS O WHERE O.SO_Number = S.SO_Number
                  AND O.Item_Code = S.Item_Code
                  AND (O.Dimension_ID = S.Dimension_ID OR (O.Dimension_ID IS NULL AND S.Dimension_ID IS NULL)))
    GROUP BY S.SO_Number, S.Item_Code, S.Dimension_ID
), Matched AS (
    SELECT O.*, ISNULL(S.DeliveredQty,0) AS ExportQty,
           CAST(O.OrderQty AS decimal(28,4)) - CAST(ISNULL(S.DeliveredQty,0) AS decimal(28,4)) AS BalanceQty
    FROM OrderKeys AS O
    LEFT JOIN ShipmentKeys AS S ON O.SO_Number = S.SO_Number AND O.Item_Code = S.Item_Code
        AND (O.Dimension_ID = S.Dimension_ID OR (O.Dimension_ID IS NULL AND S.Dimension_ID IS NULL))
), OrderTotals AS (
    SELECT SO_Number, Production_year, Production_month,
           SUM(CASE WHEN GuitarType='AG' THEN OrderQty ELSE 0 END) AS AG_OrderQty,
           SUM(CASE WHEN GuitarType='AG' THEN BalanceQty ELSE 0 END) AS AG_BalanceQty,
           SUM(CASE WHEN GuitarType='EG' THEN OrderQty ELSE 0 END) AS EG_OrderQty,
           SUM(CASE WHEN GuitarType='EG' THEN BalanceQty ELSE 0 END) AS EG_BalanceQty,
           SUM(CASE WHEN GuitarType='AG' THEN OrderAmt ELSE 0 END) AS AG_POAmt,
           SUM(CASE WHEN GuitarType='EG' THEN OrderAmt ELSE 0 END) AS EG_POAmt,
           SUM(CurrencyErrorRows) AS CurrencyErrorRows
    FROM Matched GROUP BY SO_Number, Production_year, Production_month
), POOrders AS (
    SELECT O.*, H.Account_ID, H.SO_Date, H.Due_date,
           NULLIF(LTRIM(RTRIM(H.PO_NumCustomer)),'') AS PO,
           CASE WHEN NULLIF(LTRIM(RTRIM(H.PO_NumCustomer)),'') IS NULL THEN O.SO_Number END AS BlankPO_SO
    FROM OrderTotals AS O INNER JOIN ScopedHeaders AS H ON H.SO_Number=O.SO_Number
       AND H.Production_year=O.Production_year AND H.Production_month=O.Production_month
), POTotals AS (
    SELECT Production_year, Production_month, Account_ID, PO, BlankPO_SO,
           MIN(CAST(SO_Date AS date)) AS ReceivingDate, MAX(CAST(Due_date AS date)) AS ShipDate,
           MIN(SO_Number) AS RepresentativeSO,
           COUNT_BIG(*) AS SOCount,
           COUNT(DISTINCT CAST(SO_Date AS date)) AS ReceivingDateCount,
           COUNT(DISTINCT CAST(Due_date AS date)) AS DueDateCount,
           SUM(AG_OrderQty) AS AG_OrderQty, SUM(AG_BalanceQty) AS AG_BalanceQty,
           SUM(EG_OrderQty) AS EG_OrderQty, SUM(EG_BalanceQty) AS EG_BalanceQty,
           SUM(AG_POAmt) AS AG_POAmt, SUM(EG_POAmt) AS EG_POAmt,
           SUM(CurrencyErrorRows) AS CurrencyErrorRows
    FROM POOrders
    GROUP BY Production_year, Production_month, Account_ID, PO, BlankPO_SO
)
SELECT O.ReceivingDate AS [Order Receiving Date], O.Production_year AS [Prod Year],
       O.ShipDate AS [Expected Ship. Date], O.Production_month AS [Prod Month],
       A.Account_Name AS [Customer], O.PO AS [P/O],
       ISNULL(O.AG_OrderQty,0) AS [AG Order], ISNULL(O.AG_BalanceQty,0) AS [AG Balance],
       ISNULL(O.EG_OrderQty,0) AS [EG Order], ISNULL(O.EG_BalanceQty,0) AS [EG Balance],
       CAST('' AS nvarchar(50)) AS [ETC],
       ISNULL(O.AG_POAmt,0) AS [AG PO Amt], ISNULL(O.EG_POAmt,0) AS [EG PO Amt],
       CAST(ISNULL(O.AG_POAmt,0) AS decimal(28,4))+CAST(ISNULL(O.EG_POAmt,0) AS decimal(28,4)) AS [Total Amount],
       CAST('' AS nvarchar(255)) AS [Remark],
       O.RepresentativeSO AS [SO_Number], O.Account_ID AS [Account_ID],
       CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%GIBSON%'
                  OR UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE 'GB %' THEN 'GIBSON'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%FENDER%' THEN 'FENDER'
                WHEN A.Account_ID IN (9841,256,236) THEN 'ESP'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%YAMAHA%' THEN 'YAMAHA'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%GUITAR CENTER%' THEN 'GUITAR CENTER'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%GUILD%' THEN 'GUILD'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%ZAGER%' THEN 'ZAGER'
                ELSE COALESCE(NULLIF(LTRIM(RTRIM(A.Account_Name)),''),
                        '(Unnamed account ' + CONVERT(varchar(20),A.Account_ID) + ')') END AS BuyerName,
       O.SOCount, O.ReceivingDateCount, O.DueDateCount, O.CurrencyErrorRows
FROM POTotals AS O INNER JOIN dbo.TAccount AS A ON A.Account_ID=O.Account_ID
ORDER BY O.Production_year, O.Production_month, BuyerName, A.Account_Name,
         O.ReceivingDate, O.PO, O.RepresentativeSO
OPTION (MAXRECURSION 120);
