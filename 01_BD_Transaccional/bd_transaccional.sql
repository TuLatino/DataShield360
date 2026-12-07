/* =====================================================================
   DataShield 360 - Distribuidora Andina Comercial S.A.C.
   PASO 1: Base de datos transaccional (OLTP) + datos de prueba
   Motor: SQL Server 2016+   |   Ejecutar en SSMS con F5
   ---------------------------------------------------------------------
   4 tablas:  Sucursal 1---* Venta 1---* DetalleVenta *---1 Producto
   Genera aprox. 16,000 ventas y 40,000 líneas de detalle
   (ene-2025 a oct-2026) con estacionalidad realista:
   pico en diciembre (campaña navideña) y julio (Fiestas Patrias).
   Incluye datos "sucios" a propósito para que el ETL los limpie:
   ciudades mal escritas, una categoría nula y ventas anuladas.
   ===================================================================== */

USE master;
GO
-- Re-ejecución: elimina la BD si ya existe
IF DB_ID('BD_AndinaComercial') IS NOT NULL
BEGIN
    ALTER DATABASE BD_AndinaComercial SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE BD_AndinaComercial;
END
GO
CREATE DATABASE BD_AndinaComercial;
GO
USE BD_AndinaComercial;
GO

/* ---------------------------------------------------------------------
   1. Creación de tablas con restricciones de integridad
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Sucursal (
    id_sucursal INT IDENTITY(1,1) CONSTRAINT PK_Sucursal PRIMARY KEY,
    nombre      VARCHAR(80)  NOT NULL,
    ciudad      VARCHAR(50)  NOT NULL,
    direccion   VARCHAR(150) NULL
);

CREATE TABLE dbo.Producto (
    id_producto     INT IDENTITY(1,1) CONSTRAINT PK_Producto PRIMARY KEY,
    nombre          VARCHAR(120)  NOT NULL CONSTRAINT UQ_Producto_Nombre UNIQUE,
    categoria       VARCHAR(60)   NULL,
    precio_unitario DECIMAL(10,2) NOT NULL CONSTRAINT CK_Producto_Precio CHECK (precio_unitario > 0),
    costo_unitario  DECIMAL(10,2) NOT NULL CONSTRAINT CK_Producto_Costo  CHECK (costo_unitario >= 0),
    stock           INT           NOT NULL CONSTRAINT DF_Producto_Stock DEFAULT 0
                                           CONSTRAINT CK_Producto_Stock CHECK (stock >= 0)
);

CREATE TABLE dbo.Venta (
    id_venta    INT IDENTITY(1,1) CONSTRAINT PK_Venta PRIMARY KEY,
    fecha_venta DATE        NOT NULL,
    id_sucursal INT         NOT NULL
                CONSTRAINT FK_Venta_Sucursal REFERENCES dbo.Sucursal(id_sucursal),
    estado      VARCHAR(12) NOT NULL CONSTRAINT DF_Venta_Estado DEFAULT 'COMPLETADA'
                CONSTRAINT CK_Venta_Estado CHECK (estado IN ('COMPLETADA', 'ANULADA'))
);

CREATE TABLE dbo.DetalleVenta (
    id_detalle      INT IDENTITY(1,1) CONSTRAINT PK_DetalleVenta PRIMARY KEY,
    id_venta        INT NOT NULL
                    CONSTRAINT FK_Detalle_Venta REFERENCES dbo.Venta(id_venta),
    id_producto     INT NOT NULL
                    CONSTRAINT FK_Detalle_Producto REFERENCES dbo.Producto(id_producto),
    cantidad        INT NOT NULL CONSTRAINT CK_Detalle_Cantidad CHECK (cantidad > 0),
    precio_unitario DECIMAL(10,2) NOT NULL CONSTRAINT CK_Detalle_Precio CHECK (precio_unitario > 0),
                    -- precio al momento de la venta (histórico; puede diferir del precio actual)
    descuento       DECIMAL(10,2) NOT NULL CONSTRAINT DF_Detalle_Desc DEFAULT 0
                    CONSTRAINT CK_Detalle_Desc CHECK (descuento >= 0)
);

-- Índices para las consultas y la extracción del ETL
CREATE INDEX IX_Venta_Fecha       ON dbo.Venta(fecha_venta);
CREATE INDEX IX_Detalle_Venta     ON dbo.DetalleVenta(id_venta);
CREATE INDEX IX_Detalle_Producto  ON dbo.DetalleVenta(id_producto);
GO

/* ---------------------------------------------------------------------
   2. Datos maestros
   --------------------------------------------------------------------- */
-- Ciudades escritas de forma inconsistente A PROPÓSITO (regla T1 del ETL)
INSERT INTO dbo.Sucursal (nombre, ciudad, direccion) VALUES
 ('Lima - Ate',                'Lima',       'Av. Nicolás Ayllón 4520'),
 ('Lima - Los Olivos',         'LIMA ',      'Av. Alfredo Mendiola 3698'),
 ('Arequipa - Cercado',        'Arequipa',   'Av. Ejército 710'),
 ('Arequipa - Cerro Colorado', ' arequipa',  'Av. Aviación 602'),
 ('Trujillo - Centro',         'Trujillo',   'Av. España 1850'),
 ('Trujillo - La Esperanza',   'TRUJILLO',   'Av. José Gabriel Condorcanqui 1200');

-- Producto 7 con categoría NULL A PROPÓSITO (regla T2 del ETL)
-- El producto 18 (panetón) es de temporada: solo se vende en nov-dic
INSERT INTO dbo.Producto (nombre, categoria, precio_unitario, costo_unitario, stock) VALUES
 ('Arroz Costeño 5kg',         'Abarrotes',        21.90, 17.10, 1200),
 ('Aceite Primor 1L',          'Abarrotes',        10.50,  8.20,  950),
 ('Azúcar Rubia 1kg',          'Abarrotes',         4.20,  3.40, 1500),
 ('Fideos Don Vittorio 500g',  'Abarrotes',         3.80,  2.70, 2000),
 ('Leche Gloria Six Pack',     'Lácteos',          24.90, 20.10,  800),
 ('Yogurt Laive 1L',           'Lácteos',           7.90,  5.80,  600),
 ('Mantequilla 200g',          NULL,                8.50,  6.40,  400),
 ('Detergente Bolívar 2kg',    'Limpieza',         26.50, 19.90,  700),
 ('Lejía Clorox 1L',           'Limpieza',          4.90,  3.30,  900),
 ('Jabón Camay x3',            'Cuidado personal',  7.50,  5.10,  650),
 ('Shampoo H&S 375ml',         'Cuidado personal', 18.90, 13.20,  500),
 ('Papel Higiénico Elite x12', 'Cuidado personal', 16.90, 12.80,  750),
 ('Gaseosa Inca Kola 3L',      'Bebidas',          11.50,  8.60, 1100),
 ('Agua San Luis 2.5L',        'Bebidas',           3.90,  2.50, 1300),
 ('Cerveza Pilsen Six Pack',   'Bebidas',          27.90, 21.00,  850),
 ('Chocolate Sublime x24',     'Golosinas',        19.90, 14.10,  450),
 ('Galletas Soda Field x6',    'Golosinas',         5.90,  4.10,  900),
 ('Panetón D''Onofrio 900g',   'Temporada',        32.90, 22.50,  300);
GO

/* ---------------------------------------------------------------------
   3. Generación de ventas (set-based, sin cursores)
   Técnica: se generan 30,000 fechas candidatas al azar y se aceptan
   según el peso estacional del mes (muestreo por aceptación-rechazo).
   NEWID() da un número aleatorio distinto por fila; se materializa en
   tablas temporales para que cada valor se calcule una sola vez.
   --------------------------------------------------------------------- */
SET NOCOUNT ON;

-- 3.1 Candidatos: fecha aleatoria entre 2025-01-01 y 2026-10-31 (669 días)
SELECT TOP (30000)
       DATEADD(DAY, ABS(CHECKSUM(NEWID()) % 669), CAST('2025-01-01' AS DATE)) AS f,
       ABS(CHECKSUM(NEWID()) % 10000) / 10000.0 AS r,    -- aleatorio [0,1) para aceptar/rechazar
       ABS(CHECKSUM(NEWID()) % 100)             AS rs,   -- elige sucursal
       ABS(CHECKSUM(NEWID()) % 100)             AS re    -- elige estado
INTO #cand
FROM sys.all_objects a CROSS JOIN sys.all_objects b;

-- 3.2 Ventas aceptadas según estacionalidad y crecimiento anual (+12 % en 2026)
--     Peso máximo = 1.70 * 1.12 = 1.904 (diciembre 2026)
INSERT INTO dbo.Venta (fecha_venta, id_sucursal, estado)
SELECT f,
       CASE WHEN rs < 28 THEN 1 WHEN rs < 55 THEN 2      -- Lima ≈ 55 %
            WHEN rs < 68 THEN 3 WHEN rs < 80 THEN 4      -- Arequipa ≈ 25 %
            WHEN rs < 90 THEN 5 ELSE 6 END,              -- Trujillo ≈ 20 %
       CASE WHEN re < 3 THEN 'ANULADA' ELSE 'COMPLETADA' END   -- 3 % anuladas (regla T3)
FROM #cand
WHERE r < ( CASE MONTH(f) WHEN 12 THEN 1.70 WHEN 7 THEN 1.35 WHEN 11 THEN 1.10
                          WHEN 1  THEN 0.90 WHEN 2 THEN 0.75 WHEN 3  THEN 0.95
                          ELSE 1.00 END
          * CASE WHEN YEAR(f) = 2026 THEN 1.12 ELSE 1.00 END ) / 1.904
ORDER BY f;                                              -- id_venta crece con la fecha

-- 3.3 Número de líneas por venta (1 a 4)
SELECT id_venta, fecha_venta, 1 + ABS(CHECKSUM(NEWID()) % 4) AS nlin
INTO #nl
FROM dbo.Venta;

-- 3.4 Líneas candidatas con producto y cantidad aleatorios
SELECT n.id_venta, n.fecha_venta,
       ABS(CHECKSUM(NEWID()) % 100)    AS rp,     -- elige producto
       1 + ABS(CHECKSUM(NEWID()) % 24) AS cant    -- 1 a 24 unidades
INTO #det
FROM #nl n
JOIN (VALUES (1),(2),(3),(4)) k(k) ON k.k <= n.nlin;

-- 3.5 Insertar detalle: precio histórico copiado del producto;
--     5 % de descuento por volumen desde 20 unidades
INSERT INTO dbo.DetalleVenta (id_venta, id_producto, cantidad, precio_unitario, descuento)
SELECT d.id_venta, p.id_producto, d.cant, p.precio_unitario,
       CASE WHEN d.cant >= 20 THEN ROUND(d.cant * p.precio_unitario * 0.05, 2) ELSE 0 END
FROM #det d
JOIN dbo.Producto p
  ON p.id_producto = CASE WHEN MONTH(d.fecha_venta) IN (11, 12) AND d.rp < 12 THEN 18  -- panetón
                          ELSE 1 + d.rp % 17 END;                                       -- productos 1-17

DROP TABLE #cand, #nl, #det;
GO

/* ---------------------------------------------------------------------
   4. Verificación (tomar captura para el informe)
   --------------------------------------------------------------------- */
SELECT 'Sucursal' AS tabla, COUNT(*) AS filas FROM dbo.Sucursal
UNION ALL SELECT 'Producto',     COUNT(*) FROM dbo.Producto
UNION ALL SELECT 'Venta',        COUNT(*) FROM dbo.Venta
UNION ALL SELECT 'DetalleVenta', COUNT(*) FROM dbo.DetalleVenta;

-- Ventas por mes: debe notarse el pico de julio y diciembre
SELECT YEAR(v.fecha_venta) AS anio, MONTH(v.fecha_venta) AS mes,
       COUNT(DISTINCT v.id_venta) AS ventas,
       SUM(d.cantidad * d.precio_unitario - d.descuento) AS monto_neto
FROM dbo.Venta v
JOIN dbo.DetalleVenta d ON d.id_venta = v.id_venta
WHERE v.estado = 'COMPLETADA'
GROUP BY YEAR(v.fecha_venta), MONTH(v.fecha_venta)
ORDER BY anio, mes;
