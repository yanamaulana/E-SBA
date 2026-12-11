/* SQL Server 2014; read-only. Two inclusive first-of-month parameters.
   USD amounts normalized per detail before aggregation. CurrencyRateList identifies
   source currency: no semicolon = IDR; otherwise read the second token.
   Ignore the first token and the stored numeric rate. Currency_ID is informational.
   Historical rates use
   SO_Date (calendar date), company_id, status=1. USD unchanged; IDR->USD;
   other currency->IDR->USD. Invalid/ambiguous rates flag CurrencyErrorRows;
   the updated controller MUST reject any such rows before display or export. */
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
), BuyerOrders AS (
    SELECT N.*, CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%GIBSON%'
                  OR UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE 'GB %' THEN 'GIBSON'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%FENDER%' THEN 'FENDER'
                WHEN A.Account_ID IN (9841,256,236) THEN 'ESP'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%YAMAHA%' THEN 'YAMAHA'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%GUITAR CENTER%' THEN 'GUITAR CENTER'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%GUILD%' THEN 'GUILD'
                WHEN UPPER(LTRIM(RTRIM(ISNULL(A.Account_Name,'')))) LIKE '%ZAGER%' THEN 'ZAGER'
                ELSE COALESCE(NULLIF(LTRIM(RTRIM(A.Account_Name)),''),
                        '(Unnamed account ' + CONVERT(varchar(20),A.Account_ID) + ')') END AS BuyerName
    FROM NormalizedOrders AS N
    INNER JOIN dbo.TAccount AS A ON A.Account_ID = N.Account_ID
), Monthly AS (
    SELECT BuyerName, Production_year, Production_month,
           ISNULL(SUM(CASE WHEN GuitarType='AG' THEN OrderQty ELSE 0 END),0) AS AG_OrderQty,
           ISNULL(SUM(CASE WHEN GuitarType='AG' THEN OrderAmt ELSE 0 END),0) AS AG_OrderAmt,
           ISNULL(SUM(CASE WHEN GuitarType='EG' THEN OrderQty ELSE 0 END),0) AS EG_OrderQty,
           ISNULL(SUM(CASE WHEN GuitarType='EG' THEN OrderAmt ELSE 0 END),0) AS EG_OrderAmt,
           SUM(CurrencyErrorRows) AS CurrencyErrorRows
    FROM BuyerOrders
    GROUP BY BuyerName, Production_year, Production_month
)
SELECT BuyerName, Production_year, Production_month,
       AG_OrderQty, AG_OrderAmt, EG_OrderQty, EG_OrderAmt,
       CAST(AG_OrderQty AS decimal(28,4))+CAST(EG_OrderQty AS decimal(28,4)) AS Total_OrderQty,
       CAST(AG_OrderAmt AS decimal(28,4))+CAST(EG_OrderAmt AS decimal(28,4)) AS Total_OrderAmt,
       CurrencyErrorRows
FROM Monthly ORDER BY BuyerName, Production_year, Production_month
OPTION (MAXRECURSION 120);
