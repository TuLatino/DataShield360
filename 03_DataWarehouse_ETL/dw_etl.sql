/* =====================================================================
   DataShield 360 - Distribuidora Andina Comercial S.A.C.
   Componente [1.5] Data Warehouse (esquema estrella) + proceso ETL
   Motor: SQL Server 2019+   |   Metodología: Kimball (bottom-up)
   ---------------------------------------------------------------------
   ORIGEN - BD transaccional (4 tablas; ajusta nombres a tu diagrama ER):
     BD_AndinaComercial.dbo.Sucursal     (id_sucursal, nombre, ciudad)
     BD_AndinaComercial.dbo.Producto     (id_producto, nombre, categoria, precio_unitario, costo_unitario)
     BD_AndinaComercial.dbo.Venta        (id_venta, fecha_venta, id_sucursal, estado)
     BD_AndinaComercial.dbo.DetalleVenta (id_detalle, id_venta, id_producto, cantidad, precio_unitario, descuento)
   DESTINO - Data Warehouse (4 tablas: 1 hechos + 3 dimensiones):
     FactVentas  +  DimTiempo, DimProducto, DimSucursal
   Granularidad de FactVentas: una fila por línea de detalle de venta.
   Las 3 dimensiones permiten el análisis OLAP por tiempo, producto y región.
   ===================================================================== */

/* ---------------------------------------------------------------------
   PARTE 1. Creación del Data Warehouse
   --------------------------------------------------------------------- */
IF DB_ID('DW_AndinaComercial') IS NULL
    CREATE DATABASE DW_AndinaComercial;
GO
USE DW_AndinaComercial;
GO

-- Limpieza para re-ejecución en laboratorio (orden inverso por FKs)
DROP VIEW  IF EXISTS dbo.vw_VentasAnaliticas;
DROP TABLE IF EXISTS dbo.FactVentas;
DROP TABLE IF EXISTS dbo.DimTiempo;
DROP TABLE IF EXISTS dbo.DimProducto;
DROP TABLE IF EXISTS dbo.DimSucursal;
DROP TABLE IF EXISTS dbo.ETL_Log;
DROP TABLE IF EXISTS dbo.ETL_Rechazos;
GO

/* DIMENSIÓN 1 - Tiempo: clave inteligente AAAAMMDD; jerarquía
   Año > Trimestre > Mes > Día (drill-down en el dashboard OLAP)         */
CREATE TABLE dbo.DimTiempo (
    sk_tiempo      INT          NOT NULL PRIMARY KEY,   -- ej. 20261014
    fecha          DATE         NOT NULL UNIQUE,
    anio           SMALLINT     NOT NULL,
    trimestre      TINYINT      NOT NULL,
    mes            TINYINT      NOT NULL,
    nombre_mes     VARCHAR(15)  NOT NULL,
    dia            TINYINT      NOT NULL,
    dia_semana     VARCHAR(15)  NOT NULL,
    es_fin_semana  BIT          NOT NULL,
    temporada      VARCHAR(25)  NOT NULL   -- Campaña navideña, Fiestas Patrias, Regular
);

/* DIMENSIÓN 2 - Producto: jerarquía Categoría > Producto                */
CREATE TABLE dbo.DimProducto (
    sk_producto     INT IDENTITY(1,1) PRIMARY KEY,      -- clave sustituta
    id_producto     INT           NOT NULL UNIQUE,      -- clave de negocio (OLTP)
    nombre_producto VARCHAR(120)  NOT NULL,
    categoria       VARCHAR(60)   NOT NULL,
    precio_lista    DECIMAL(10,2) NOT NULL,
    costo_unitario  DECIMAL(10,2) NOT NULL
);

/* DIMENSIÓN 3 - Sucursal: jerarquía Región > Ciudad > Sucursal          */
CREATE TABLE dbo.DimSucursal (
    sk_sucursal     INT IDENTITY(1,1) PRIMARY KEY,
    id_sucursal     INT          NOT NULL UNIQUE,
    nombre_sucursal VARCHAR(80)  NOT NULL,
    ciudad          VARCHAR(50)  NOT NULL,
    region          VARCHAR(20)  NOT NULL            -- Costa Centro / Sur / Norte
);

/* TABLA DE HECHOS: medidas aditivas + FK a cada dimensión               */
CREATE TABLE dbo.FactVentas (
    sk_fact         BIGINT IDENTITY(1,1) PRIMARY KEY,
    sk_tiempo       INT    NOT NULL REFERENCES dbo.DimTiempo(sk_tiempo),
    sk_producto     INT    NOT NULL REFERENCES dbo.DimProducto(sk_producto),
    sk_sucursal     INT    NOT NULL REFERENCES dbo.DimSucursal(sk_sucursal),
    id_venta        INT    NOT NULL,                 -- dimensión degenerada
    id_detalle      INT    NOT NULL UNIQUE,          -- evita cargar duplicados
    cantidad        INT    NOT NULL,
    monto_bruto     DECIMAL(12,2) NOT NULL,          -- cantidad * precio
    monto_descuento DECIMAL(12,2) NOT NULL,
    monto_neto      DECIMAL(12,2) NOT NULL,          -- bruto - descuento
    costo_total     DECIMAL(12,2) NOT NULL,
    margen          DECIMAL(12,2) NOT NULL           -- neto - costo
);
CREATE INDEX IX_Fact_Tiempo   ON dbo.FactVentas(sk_tiempo)   INCLUDE (monto_neto, cantidad);
CREATE INDEX IX_Fact_Producto ON dbo.FactVentas(sk_producto) INCLUDE (monto_neto, margen);

/* Tablas de control del ETL (auditoría; no forman parte del modelo dimensional) */
CREATE TABLE dbo.ETL_Log (
    id_log           INT IDENTITY PRIMARY KEY,
    fecha_inicio     DATETIME2 NOT NULL,
    fecha_fin        DATETIME2 NULL,
    estado           VARCHAR(10) NOT NULL,           -- OK / ERROR
    filas_fact       INT NULL,
    filas_rechazadas INT NULL,
    mensaje          NVARCHAR(4000) NULL
);
CREATE TABLE dbo.ETL_Rechazos (
    id_rechazo INT IDENTITY PRIMARY KEY,
    id_detalle INT,
    motivo     VARCHAR(100),
    fecha      DATETIME2 DEFAULT SYSDATETIME()
);
GO

/* ---------------------------------------------------------------------
   PARTE 2. Carga de DimTiempo (se genera, no se extrae)
   v2: optimizada tras la primera ejecución (183 s): se reemplazó el bucle
   WHILE y la función FORMAT() por operaciones en bloque
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_CargarDimTiempo
    @desde DATE, @hasta DATE
AS
BEGIN
    SET NOCOUNT ON;
    -- Versión optimizada: una sola inserción en bloque (set-based) en lugar
    -- de un bucle WHILE día por día. Los nombres de mes y día se obtienen
    -- con CHOOSE, así no dependen del idioma de la sesión.
    ;WITH n AS (
        SELECT TOP (DATEDIFF(DAY, @desde, @hasta) + 1)
               ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS i
        FROM sys.all_objects a CROSS JOIN sys.all_objects b
    ), f AS (
        SELECT DATEADD(DAY, i, @desde) AS fecha,
               (DATEPART(WEEKDAY, DATEADD(DAY, i, @desde)) + @@DATEFIRST - 2) % 7 + 1 AS dsem  -- lunes=1 ... domingo=7
        FROM n
    )
    INSERT INTO dbo.DimTiempo
    SELECT CONVERT(INT, CONVERT(CHAR(8), fecha, 112)),          -- AAAAMMDD sin FORMAT()
           fecha, YEAR(fecha), DATEPART(QUARTER, fecha), MONTH(fecha),
           CHOOSE(MONTH(fecha), 'Enero','Febrero','Marzo','Abril','Mayo','Junio',
                  'Julio','Agosto','Septiembre','Octubre','Noviembre','Diciembre'),
           DAY(fecha),
           CHOOSE(dsem, 'Lunes','Martes','Miércoles','Jueves','Viernes','Sábado','Domingo'),
           CASE WHEN dsem IN (6, 7) THEN 1 ELSE 0 END,
           CASE WHEN MONTH(fecha) = 12 THEN 'Campaña navideña'
                WHEN MONTH(fecha) = 7  THEN 'Fiestas Patrias'
                ELSE 'Regular' END
    FROM f
    WHERE NOT EXISTS (SELECT 1 FROM dbo.DimTiempo d WHERE d.fecha = f.fecha);
END;
GO

/* ---------------------------------------------------------------------
   PARTE 3. Procedimiento ETL principal
   E: extrae de BD_AndinaComercial a tablas temporales (staging)
   T: aplica 4 reglas de transformación / limpieza
   L: carga dimensiones con MERGE (SCD tipo 1) y hechos incrementales
   La carga va en una transacción: si algo falla, ROLLBACK completo.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_ETL_CargarDW
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @id_log INT, @filas INT = 0, @rech INT = 0;
    DECLARE @t0 DATETIME2 = SYSDATETIME(), @t1 DATETIME2, @t2 DATETIME2;   -- medición por fase

    INSERT INTO dbo.ETL_Log (fecha_inicio, estado) VALUES (SYSDATETIME(), 'EN CURSO');
    SET @id_log = SCOPE_IDENTITY();

    BEGIN TRY
        /* ============ E: EXTRACCIÓN a staging ============ */
        SELECT * INTO #stgSucursal FROM BD_AndinaComercial.dbo.Sucursal;
        SELECT * INTO #stgProducto FROM BD_AndinaComercial.dbo.Producto;

        -- Extracción INCREMENTAL: solo detalles aún no procesados, es decir,
        -- que no estén cargados en FactVentas NI registrados como rechazados.
        -- (Corrección v3: antes solo se excluían los ya cargados, por lo que
        --  las ventas anuladas se volvían a rechazar en cada ejecución.)
        SELECT d.id_detalle, d.id_venta, d.id_producto, d.cantidad,
               d.precio_unitario, ISNULL(d.descuento, 0) AS descuento,
               v.fecha_venta, v.id_sucursal, v.estado
        INTO #stgVentas
        FROM BD_AndinaComercial.dbo.DetalleVenta d
        JOIN BD_AndinaComercial.dbo.Venta v ON v.id_venta = d.id_venta
        WHERE NOT EXISTS (SELECT 1 FROM dbo.FactVentas f   WHERE f.id_detalle = d.id_detalle)
          AND NOT EXISTS (SELECT 1 FROM dbo.ETL_Rechazos r WHERE r.id_detalle = d.id_detalle);

        SET @t1 = SYSDATETIME();                    -- fin de la extracción

        /* ============ T: TRANSFORMACIÓN ============ */

        -- Regla T1. Estandarizar texto: quitar espacios y unificar mayúsculas
        --           ("LIMA ", " lima" -> "Lima")
        UPDATE #stgSucursal SET
            ciudad = UPPER(LEFT(LTRIM(ciudad),1)) + LOWER(SUBSTRING(LTRIM(RTRIM(ciudad)),2,50));
        UPDATE #stgProducto SET
            nombre = LTRIM(RTRIM(nombre));

        -- Regla T2. Tratamiento de nulos con valores por defecto controlados
        UPDATE #stgProducto SET categoria      = ISNULL(NULLIF(LTRIM(categoria),''), 'SIN CATEGORÍA'),
                                costo_unitario = ISNULL(costo_unitario, 0);

        -- Regla T3. Validación de calidad: registrar y descartar líneas inválidas
        --           (cantidad o precio <= 0, ventas anuladas)
        INSERT INTO dbo.ETL_Rechazos (id_detalle, motivo)
        SELECT id_detalle,
               CASE WHEN cantidad <= 0        THEN 'Cantidad no positiva'
                    WHEN precio_unitario <= 0 THEN 'Precio no positivo'
                    ELSE 'Venta anulada' END
        FROM #stgVentas
        WHERE cantidad <= 0 OR precio_unitario <= 0 OR estado = 'ANULADA';
        SET @rech = @@ROWCOUNT;

        DELETE FROM #stgVentas
        WHERE cantidad <= 0 OR precio_unitario <= 0 OR estado = 'ANULADA';

        -- Regla T4. Eliminación de duplicados (misma línea extraída 2 veces)
        ;WITH dup AS (
            SELECT *, ROW_NUMBER() OVER (PARTITION BY id_detalle ORDER BY id_detalle) AS rn
            FROM #stgVentas)
        DELETE FROM dup WHERE rn > 1;

        -- (Derivaciones: la región se calcula en el MERGE de DimSucursal y
        --  las medidas monto_neto, costo_total y margen en la carga de hechos)

        SET @t2 = SYSDATETIME();                    -- fin de la transformación

        /* ============ L: CARGA ============ */
        BEGIN TRANSACTION;

        -- Asegurar que existan todas las fechas en DimTiempo
        DECLARE @fmin DATE = (SELECT MIN(CAST(fecha_venta AS DATE)) FROM #stgVentas),
                @fmax DATE = (SELECT MAX(CAST(fecha_venta AS DATE)) FROM #stgVentas);
        IF @fmin IS NOT NULL EXEC dbo.usp_CargarDimTiempo @fmin, @fmax;

        -- Dimensiones: MERGE = inserta nuevos y actualiza cambios (SCD tipo 1)
        MERGE dbo.DimSucursal AS t
        USING (SELECT id_sucursal, nombre, ciudad,
                      CASE ciudad WHEN 'Lima'     THEN 'Costa Centro'
                                  WHEN 'Arequipa' THEN 'Sur'
                                  WHEN 'Trujillo' THEN 'Norte'
                                  ELSE 'Otra' END AS region      -- atributo derivado
               FROM #stgSucursal) AS s
        ON t.id_sucursal = s.id_sucursal
        WHEN MATCHED THEN UPDATE SET nombre_sucursal = s.nombre, ciudad = s.ciudad, region = s.region
        WHEN NOT MATCHED THEN INSERT (id_sucursal, nombre_sucursal, ciudad, region)
                              VALUES (s.id_sucursal, s.nombre, s.ciudad, s.region);

        MERGE dbo.DimProducto AS t
        USING #stgProducto AS s
        ON t.id_producto = s.id_producto
        WHEN MATCHED THEN UPDATE SET nombre_producto = s.nombre, categoria = s.categoria,
                                     precio_lista = s.precio_unitario, costo_unitario = s.costo_unitario
        WHEN NOT MATCHED THEN INSERT (id_producto, nombre_producto, categoria, precio_lista, costo_unitario)
                              VALUES (s.id_producto, s.nombre, s.categoria, s.precio_unitario, s.costo_unitario);

        -- Hechos: búsqueda de claves sustitutas + cálculo de medidas
        INSERT INTO dbo.FactVentas (sk_tiempo, sk_producto, sk_sucursal,
                                    id_venta, id_detalle, cantidad, monto_bruto,
                                    monto_descuento, monto_neto, costo_total, margen)
        SELECT  CONVERT(INT, CONVERT(CHAR(8), v.fecha_venta, 112)),   -- AAAAMMDD sin FORMAT()
                dp.sk_producto, ds.sk_sucursal,
                v.id_venta, v.id_detalle, v.cantidad,
                v.cantidad * v.precio_unitario,
                v.descuento,
                v.cantidad * v.precio_unitario - v.descuento,
                v.cantidad * dp.costo_unitario,
                (v.cantidad * v.precio_unitario - v.descuento) - v.cantidad * dp.costo_unitario
        FROM #stgVentas v
        JOIN dbo.DimProducto dp ON dp.id_producto = v.id_producto
        JOIN dbo.DimSucursal ds ON ds.id_sucursal = v.id_sucursal;
        SET @filas = @@ROWCOUNT;

        COMMIT TRANSACTION;

        UPDATE dbo.ETL_Log SET fecha_fin = SYSDATETIME(), estado = 'OK',
               filas_fact = @filas, filas_rechazadas = @rech,
               mensaje = CONCAT('Carga completada. E: ', DATEDIFF(MILLISECOND, @t0, @t1),
                                ' ms | T: ', DATEDIFF(MILLISECOND, @t1, @t2),
                                ' ms | L: ', DATEDIFF(MILLISECOND, @t2, SYSDATETIME()), ' ms')
        WHERE id_log = @id_log;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;   -- el DW queda como estaba
        UPDATE dbo.ETL_Log SET fecha_fin = SYSDATETIME(), estado = 'ERROR',
               mensaje = CONCAT('Línea ', ERROR_LINE(), ': ', ERROR_MESSAGE())
        WHERE id_log = @id_log;
        THROW;                                     -- re-lanza el error al llamador
    END CATCH
END;
GO

/* ---------------------------------------------------------------------
   PARTE 4. Ejecución y verificación (tomar capturas para el informe)
   --------------------------------------------------------------------- */
EXEC dbo.usp_ETL_CargarDW;

SELECT TOP 5 * FROM dbo.ETL_Log ORDER BY id_log DESC;            -- bitácora
SELECT motivo, COUNT(*) AS filas FROM dbo.ETL_Rechazos GROUP BY motivo;

-- Consulta OLAP de validación: ventas netas por región y trimestre (ROLLUP)
SELECT ds.region, dt.anio, dt.trimestre,
       SUM(f.monto_neto) AS ventas_netas,
       SUM(f.margen)     AS margen
FROM dbo.FactVentas f
JOIN dbo.DimSucursal ds ON ds.sk_sucursal = f.sk_sucursal
JOIN dbo.DimTiempo   dt ON dt.sk_tiempo   = f.sk_tiempo
GROUP BY ROLLUP (ds.region, dt.anio, dt.trimestre)
ORDER BY ds.region, dt.anio, dt.trimestre;
GO

-- Vista plana para Power BI y para exportar a CSV -> PySpark
CREATE OR ALTER VIEW dbo.vw_VentasAnaliticas AS
SELECT f.id_venta, dt.fecha, dt.anio, dt.mes, dt.temporada,
       ds.ciudad, ds.region, dp.nombre_producto AS producto, dp.categoria,
       f.cantidad, f.monto_neto, f.margen
FROM dbo.FactVentas f
JOIN dbo.DimTiempo   dt ON dt.sk_tiempo   = f.sk_tiempo
JOIN dbo.DimSucursal ds ON ds.sk_sucursal = f.sk_sucursal
JOIN dbo.DimProducto dp ON dp.sk_producto = f.sk_producto;
GO
