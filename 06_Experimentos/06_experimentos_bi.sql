/* =====================================================================
   DataShield 360 - Distribuidora Andina Comercial S.A.C.
   06_experimentos_bi.sql  -  Experimentos de la solución BI
   ---------------------------------------------------------------------
   EXP-01  Misma pregunta de negocio sobre el modelo transaccional (OLTP)
           vs. el Data Warehouse en estrella, con caché fría y caliente.
           2 consultas x 2 modelos x 2 condiciones de caché.
           Repeticiones: 5 en frío y 10 en caliente (+1 calentamiento).
   EXP-02  Proceso ETL automatizado: carga completa (3 rep.), incremental
           sin datos nuevos (3 rep.) e incremental con 500 ventas nuevas
           (3 rep., dentro de una transacción que luego se revierte).
   Cada medición se guarda sola en dbo.ExpResultados.
   Al final: entorno, resumen estadístico, consistencia OLTP vs DW y
   perfil de calidad del dataset original vs procesado.
   Requisitos: 01, 03 y 05 ejecutados; usuario sysadmin.
   Duración aproximada: 3 a 10 minutos.
   ===================================================================== */
SET NOCOUNT ON;
USE DW_AndinaComercial;
GO

DROP TABLE IF EXISTS dbo.ExpResultados;
CREATE TABLE dbo.ExpResultados (
    id           INT IDENTITY(1,1) PRIMARY KEY,
    experimento  VARCHAR(10)   NOT NULL,
    escenario    VARCHAR(80)   NOT NULL,
    condicion    VARCHAR(20)   NOT NULL,
    repeticion   INT           NOT NULL,
    duracion_ms  DECIMAL(12,3) NOT NULL,
    filas        INT           NULL,
    fecha        DATETIME2     NOT NULL DEFAULT SYSDATETIME()
);
GO

/* Procedimiento de medición: ejecuta una consulta N veces y registra cada tiempo */
CREATE OR ALTER PROCEDURE dbo.usp_Exp_MedirConsulta
    @experimento VARCHAR(10), @escenario VARCHAR(80), @sql NVARCHAR(MAX),
    @reps INT, @frio BIT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @i INT = 1, @t0 DATETIME2(7), @filas INT;
    IF @frio = 0   -- calentamiento: se ejecuta una vez y no se registra
        EXEC sp_executesql @sql, N'@filas INT OUTPUT', @filas OUTPUT;
    WHILE @i <= @reps
    BEGIN
        IF @frio = 1
        BEGIN   -- caché fría: se vacían páginas en memoria y planes compilados
            EXEC (N'USE BD_AndinaComercial; CHECKPOINT;');
            CHECKPOINT;
            DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
            DBCC FREEPROCCACHE WITH NO_INFOMSGS;
        END
        SET @t0 = SYSDATETIME();
        EXEC sp_executesql @sql, N'@filas INT OUTPUT', @filas OUTPUT;
        INSERT INTO dbo.ExpResultados (experimento, escenario, condicion, repeticion, duracion_ms, filas)
        VALUES (@experimento, @escenario,
                CASE @frio WHEN 1 THEN 'Caché fría' ELSE 'Caché caliente' END,
                @i, DATEDIFF_BIG(MICROSECOND, @t0, SYSDATETIME()) / 1000.0, @filas);
        SET @i += 1;
    END
END;
GO

/* ---------------------------------------------------------------------
   EXP-01: OLTP normalizado vs Data Warehouse en estrella
   Q1 = ventas netas por región, año y trimestre
   Q2 = ventas netas y margen por categoría
   Los resultados se guardan en #r para no medir el envío al cliente.
   --------------------------------------------------------------------- */
DECLARE @q1_oltp NVARCHAR(MAX) = N'
SELECT CASE UPPER(LTRIM(RTRIM(s.ciudad))) WHEN ''LIMA'' THEN ''Costa Centro''
            WHEN ''AREQUIPA'' THEN ''Sur'' WHEN ''TRUJILLO'' THEN ''Norte'' ELSE ''Otra'' END AS region,
       YEAR(v.fecha_venta) AS anio, DATEPART(QUARTER, v.fecha_venta) AS trimestre,
       SUM(d.cantidad * d.precio_unitario - d.descuento) AS ventas_netas
INTO #r
FROM BD_AndinaComercial.dbo.DetalleVenta d
JOIN BD_AndinaComercial.dbo.Venta v    ON v.id_venta = d.id_venta
JOIN BD_AndinaComercial.dbo.Sucursal s ON s.id_sucursal = v.id_sucursal
WHERE v.estado = ''COMPLETADA''
GROUP BY CASE UPPER(LTRIM(RTRIM(s.ciudad))) WHEN ''LIMA'' THEN ''Costa Centro''
            WHEN ''AREQUIPA'' THEN ''Sur'' WHEN ''TRUJILLO'' THEN ''Norte'' ELSE ''Otra'' END,
         YEAR(v.fecha_venta), DATEPART(QUARTER, v.fecha_venta);
SET @filas = @@ROWCOUNT;';

DECLARE @q1_dw NVARCHAR(MAX) = N'
SELECT ds.region, dt.anio, dt.trimestre, SUM(f.monto_neto) AS ventas_netas
INTO #r
FROM dbo.FactVentas f
JOIN dbo.DimSucursal ds ON ds.sk_sucursal = f.sk_sucursal
JOIN dbo.DimTiempo   dt ON dt.sk_tiempo   = f.sk_tiempo
GROUP BY ds.region, dt.anio, dt.trimestre;
SET @filas = @@ROWCOUNT;';

DECLARE @q2_oltp NVARCHAR(MAX) = N'
SELECT ISNULL(NULLIF(LTRIM(RTRIM(p.categoria)), ''''), ''SIN CATEGORÍA'') AS categoria,
       SUM(d.cantidad * d.precio_unitario - d.descuento) AS ventas_netas,
       SUM(d.cantidad * d.precio_unitario - d.descuento - d.cantidad * p.costo_unitario) AS margen
INTO #r
FROM BD_AndinaComercial.dbo.DetalleVenta d
JOIN BD_AndinaComercial.dbo.Venta v    ON v.id_venta = d.id_venta
JOIN BD_AndinaComercial.dbo.Producto p ON p.id_producto = d.id_producto
WHERE v.estado = ''COMPLETADA''
GROUP BY ISNULL(NULLIF(LTRIM(RTRIM(p.categoria)), ''''), ''SIN CATEGORÍA'');
SET @filas = @@ROWCOUNT;';

DECLARE @q2_dw NVARCHAR(MAX) = N'
SELECT dp.categoria, SUM(f.monto_neto) AS ventas_netas, SUM(f.margen) AS margen
INTO #r
FROM dbo.FactVentas f
JOIN dbo.DimProducto dp ON dp.sk_producto = f.sk_producto
GROUP BY dp.categoria;
SET @filas = @@ROWCOUNT;';

EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q1 región-trimestre | OLTP',          @q1_oltp, 5,  1;
EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q1 región-trimestre | DW estrella',   @q1_dw,   5,  1;
EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q2 margen por categoría | OLTP',        @q2_oltp, 5,  1;
EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q2 margen por categoría | DW estrella', @q2_dw,   5,  1;
EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q1 región-trimestre | OLTP',          @q1_oltp, 10, 0;
EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q1 región-trimestre | DW estrella',   @q1_dw,   10, 0;
EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q2 margen por categoría | OLTP',        @q2_oltp, 10, 0;
EXEC dbo.usp_Exp_MedirConsulta 'EXP-01', 'Q2 margen por categoría | DW estrella', @q2_dw,   10, 0;
GO

/* ---------------------------------------------------------------------
   EXP-02: proceso ETL automatizado (usp_ETL_CargarDW)
   --------------------------------------------------------------------- */
DECLARE @i INT, @t0 DATETIME2(7), @filas INT;

-- 2a. Carga completa desde cero, caché fría (3 repeticiones)
SET @i = 1;
WHILE @i <= 3
BEGIN
    DELETE FROM dbo.FactVentas;
    DELETE FROM dbo.ETL_Rechazos;
    CHECKPOINT;
    DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
    SET @t0 = SYSDATETIME();
    EXEC dbo.usp_ETL_CargarDW;
    SELECT TOP 1 @filas = filas_fact FROM dbo.ETL_Log ORDER BY id_log DESC;
    INSERT INTO dbo.ExpResultados (experimento, escenario, condicion, repeticion, duracion_ms, filas)
    VALUES ('EXP-02', 'ETL carga completa', 'Caché fría', @i,
            DATEDIFF_BIG(MICROSECOND, @t0, SYSDATETIME()) / 1000.0, @filas);
    SET @i += 1;
END

-- 2b. Carga incremental sin datos nuevos (3 repeticiones)
SET @i = 1;
WHILE @i <= 3
BEGIN
    SET @t0 = SYSDATETIME();
    EXEC dbo.usp_ETL_CargarDW;
    SELECT TOP 1 @filas = filas_fact FROM dbo.ETL_Log ORDER BY id_log DESC;
    INSERT INTO dbo.ExpResultados (experimento, escenario, condicion, repeticion, duracion_ms, filas)
    VALUES ('EXP-02', 'ETL incremental sin datos nuevos', 'Caché caliente', @i,
            DATEDIFF_BIG(MICROSECOND, @t0, SYSDATETIME()) / 1000.0, @filas);
    SET @i += 1;
END

-- 2c. Carga incremental con 500 ventas nuevas (3 repeticiones).
--     Todo ocurre dentro de una transacción que se revierte al final,
--     para no alterar los datos del dashboard. Las variables de tabla
--     conservan las mediciones aunque la transacción se revierta.
DECLARE @med TABLE (rep INT, ms DECIMAL(12,3), filas INT);
DECLARE @nuevas TABLE (id_venta INT);
DECLARE @det TABLE (id_venta INT, id_producto INT, cantidad INT);
SET @i = 1;
WHILE @i <= 3
BEGIN
    DELETE FROM @nuevas;
    DELETE FROM @det;
    BEGIN TRANSACTION;
        INSERT INTO BD_AndinaComercial.dbo.Venta (fecha_venta, id_sucursal, estado)
        OUTPUT inserted.id_venta INTO @nuevas
        SELECT TOP (500) DATEADD(DAY, ABS(CHECKSUM(NEWID())) % 31, CAST('2026-10-01' AS DATE)),
               1 + ABS(CHECKSUM(NEWID())) % 6, 'COMPLETADA'
        FROM sys.all_objects;

        INSERT INTO @det
        SELECT id_venta, 1 + ABS(CHECKSUM(NEWID())) % 17, 1 + ABS(CHECKSUM(NEWID())) % 24
        FROM @nuevas;

        INSERT INTO BD_AndinaComercial.dbo.DetalleVenta (id_venta, id_producto, cantidad, precio_unitario, descuento)
        SELECT d.id_venta, d.id_producto, d.cantidad, p.precio_unitario, 0
        FROM @det d
        JOIN BD_AndinaComercial.dbo.Producto p ON p.id_producto = d.id_producto;

        SET @t0 = SYSDATETIME();
        EXEC dbo.usp_ETL_CargarDW;
        SELECT TOP 1 @filas = filas_fact FROM dbo.ETL_Log ORDER BY id_log DESC;
        INSERT INTO @med VALUES (@i, DATEDIFF_BIG(MICROSECOND, @t0, SYSDATETIME()) / 1000.0, @filas);
    ROLLBACK TRANSACTION;
    SET @i += 1;
END
INSERT INTO dbo.ExpResultados (experimento, escenario, condicion, repeticion, duracion_ms, filas)
SELECT 'EXP-02', 'ETL incremental con 500 ventas nuevas', 'Caché caliente', rep, ms, filas FROM @med;
GO

/* ---------------------------------------------------------------------
   RESULTADOS (tomar captura de los 4 resultados siguientes)
   --------------------------------------------------------------------- */
-- R1. Entorno de ejecución
SELECT CAST(SERVERPROPERTY('ProductVersion') AS VARCHAR(30)) AS version_sql,
       CAST(SERVERPROPERTY('Edition') AS VARCHAR(60))        AS edicion,
       cpu_count                                              AS nucleos_logicos,
       physical_memory_kb / 1024                              AS ram_mb,
       SYSDATETIME()                                          AS fecha_ejecucion,
       SUSER_SNAME()                                          AS responsable
FROM sys.dm_os_sys_info;

-- R2. Resumen estadístico por escenario
SELECT experimento, escenario, condicion,
       COUNT(*)                                                  AS n,
       CAST(AVG(duracion_ms) AS DECIMAL(12,2))                   AS promedio_ms,
       CAST(STDEV(duracion_ms) AS DECIMAL(12,2))                 AS desv_est_ms,
       CAST(100 * STDEV(duracion_ms) / NULLIF(AVG(duracion_ms), 0) AS DECIMAL(6,1)) AS cv_pct,
       MIN(duracion_ms)                                          AS minimo_ms,
       MAX(duracion_ms)                                          AS maximo_ms,
       MAX(filas)                                                AS filas
FROM dbo.ExpResultados
GROUP BY experimento, escenario, condicion
ORDER BY experimento, condicion, escenario;

-- R3. Consistencia: ¿OLTP y DW dan el mismo resultado de negocio?
WITH q1o AS (
    SELECT CASE UPPER(LTRIM(RTRIM(s.ciudad))) WHEN 'LIMA' THEN 'Costa Centro'
                WHEN 'AREQUIPA' THEN 'Sur' WHEN 'TRUJILLO' THEN 'Norte' END AS region,
           YEAR(v.fecha_venta) AS anio, DATEPART(QUARTER, v.fecha_venta) AS trimestre,
           SUM(d.cantidad * d.precio_unitario - d.descuento) AS ventas
    FROM BD_AndinaComercial.dbo.DetalleVenta d
    JOIN BD_AndinaComercial.dbo.Venta v    ON v.id_venta = d.id_venta
    JOIN BD_AndinaComercial.dbo.Sucursal s ON s.id_sucursal = v.id_sucursal
    WHERE v.estado = 'COMPLETADA'
    GROUP BY CASE UPPER(LTRIM(RTRIM(s.ciudad))) WHEN 'LIMA' THEN 'Costa Centro'
                WHEN 'AREQUIPA' THEN 'Sur' WHEN 'TRUJILLO' THEN 'Norte' END,
             YEAR(v.fecha_venta), DATEPART(QUARTER, v.fecha_venta)),
q1d AS (
    SELECT ds.region, dt.anio, dt.trimestre, SUM(f.monto_neto) AS ventas
    FROM dbo.FactVentas f
    JOIN dbo.DimSucursal ds ON ds.sk_sucursal = f.sk_sucursal
    JOIN dbo.DimTiempo   dt ON dt.sk_tiempo   = f.sk_tiempo
    GROUP BY ds.region, dt.anio, dt.trimestre)
SELECT 'Q1 región-trimestre' AS consulta,
       (SELECT COUNT(*) FROM q1o) AS grupos_oltp,
       (SELECT COUNT(*) FROM q1d) AS grupos_dw,
       (SELECT COUNT(*) FROM (SELECT * FROM q1o EXCEPT SELECT * FROM q1d) x) AS grupos_diferentes,
       (SELECT SUM(ventas) FROM q1o) AS total_oltp,
       (SELECT SUM(ventas) FROM q1d) AS total_dw;

-- R4. Perfil de calidad: dataset original (OLTP) vs procesado (DW)
SELECT 'Líneas de detalle de venta' AS control,
       CAST((SELECT COUNT(*) FROM BD_AndinaComercial.dbo.DetalleVenta) AS DECIMAL(14,2)) AS original,
       CAST((SELECT COUNT(*) FROM dbo.FactVentas) AS DECIMAL(14,2)) AS procesado
UNION ALL
SELECT 'Líneas de ventas anuladas (rechazadas)',
       (SELECT COUNT(*) FROM BD_AndinaComercial.dbo.DetalleVenta d
          JOIN BD_AndinaComercial.dbo.Venta v ON v.id_venta = d.id_venta WHERE v.estado = 'ANULADA'),
       (SELECT COUNT(*) FROM dbo.ETL_Rechazos)
UNION ALL
SELECT 'Variantes de escritura de ciudad',
       (SELECT COUNT(DISTINCT CAST(ciudad AS VARBINARY(100))) FROM BD_AndinaComercial.dbo.Sucursal),
       (SELECT COUNT(DISTINCT CAST(ciudad AS VARBINARY(100))) FROM dbo.DimSucursal)
UNION ALL
SELECT 'Productos sin categoría',
       (SELECT COUNT(*) FROM BD_AndinaComercial.dbo.Producto WHERE categoria IS NULL OR LTRIM(categoria) = ''),
       (SELECT COUNT(*) FROM dbo.DimProducto WHERE categoria IS NULL)
UNION ALL
SELECT 'Duplicados por id_detalle',
       (SELECT COUNT(*) - COUNT(DISTINCT id_detalle) FROM BD_AndinaComercial.dbo.DetalleVenta),
       (SELECT COUNT(*) - COUNT(DISTINCT id_detalle) FROM dbo.FactVentas)
UNION ALL
SELECT 'Ventas netas totales (S/)',
       (SELECT SUM(d.cantidad * d.precio_unitario - d.descuento) FROM BD_AndinaComercial.dbo.DetalleVenta d
          JOIN BD_AndinaComercial.dbo.Venta v ON v.id_venta = d.id_venta WHERE v.estado = 'COMPLETADA'),
       (SELECT SUM(monto_neto) FROM dbo.FactVentas);

-- Detalle de todas las mediciones (para el anexo)
SELECT * FROM dbo.ExpResultados ORDER BY id;
