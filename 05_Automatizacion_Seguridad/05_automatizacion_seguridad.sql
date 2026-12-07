/* =====================================================================
   DataShield 360 - Distribuidora Andina Comercial S.A.C.
   05_automatizacion_seguridad.sql
   ---------------------------------------------------------------------
   1. Auditoría y alertas (tablas de soporte)
   2. Triggers de auditoría y de alerta de stock
   3. Procedimientos almacenados transaccionales
   4. Demostración de la automatización
   5. Seguridad: roles, usuarios de prueba y pruebas de permisos
   6. Respaldo FULL + DIFERENCIAL + LOG y prueba de restauración (RPO/RTO)
   7. Jobs programados (SQL Server Agent): ETL diario y respaldos
   Requisitos: haber ejecutado bd_transaccional.sql y dw_etl.sql,
               y conectarse con un usuario sysadmin.
   Ejecutar completo con F5. Tomar captura de cada resultado.
   ===================================================================== */
SET NOCOUNT ON;
USE BD_AndinaComercial;
GO

/* ---------------------------------------------------------------------
   1. Tablas de soporte
   --------------------------------------------------------------------- */
DROP TABLE IF EXISTS dbo.AuditoriaVentas;
DROP TABLE IF EXISTS dbo.AlertaStock;

CREATE TABLE dbo.AuditoriaVentas (
    id_auditoria   INT IDENTITY(1,1) PRIMARY KEY,
    tabla          VARCHAR(30)    NOT NULL,
    operacion      VARCHAR(10)    NOT NULL,          -- UPDATE / DELETE
    id_registro    INT            NOT NULL,
    valor_anterior NVARCHAR(400)  NULL,
    valor_nuevo    NVARCHAR(400)  NULL,
    usuario        SYSNAME        NOT NULL DEFAULT SUSER_SNAME(),
    fecha          DATETIME2      NOT NULL DEFAULT SYSDATETIME()
);

CREATE TABLE dbo.AlertaStock (
    id_alerta    INT IDENTITY(1,1) PRIMARY KEY,
    id_producto  INT       NOT NULL,
    stock_actual INT       NOT NULL,
    fecha        DATETIME2 NOT NULL DEFAULT SYSDATETIME()
);
GO

/* ---------------------------------------------------------------------
   2. Triggers
   --------------------------------------------------------------------- */
-- 2.1 Auditoría de cambios y eliminaciones de ventas (quién, cuándo, qué)
CREATE OR ALTER TRIGGER dbo.trg_Venta_Auditoria
ON dbo.Venta
AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO dbo.AuditoriaVentas (tabla, operacion, id_registro, valor_anterior, valor_nuevo)
    SELECT 'Venta',
           CASE WHEN i.id_venta IS NULL THEN 'DELETE' ELSE 'UPDATE' END,
           d.id_venta,
           CONCAT('estado=', d.estado, '; fecha=', d.fecha_venta, '; sucursal=', d.id_sucursal),
           CASE WHEN i.id_venta IS NULL THEN NULL
                ELSE CONCAT('estado=', i.estado, '; fecha=', i.fecha_venta, '; sucursal=', i.id_sucursal) END
    FROM deleted d
    LEFT JOIN inserted i ON i.id_venta = d.id_venta;
END;
GO

-- 2.2 Auditoría de cambios de precio + alerta automática de stock bajo
CREATE OR ALTER TRIGGER dbo.trg_Producto_Auditoria
ON dbo.Producto
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    -- Solo se auditan cambios de precio (el stock cambia con cada venta)
    INSERT INTO dbo.AuditoriaVentas (tabla, operacion, id_registro, valor_anterior, valor_nuevo)
    SELECT 'Producto', 'UPDATE', d.id_producto,
           CONCAT('precio=', d.precio_unitario), CONCAT('precio=', i.precio_unitario)
    FROM deleted d
    JOIN inserted i ON i.id_producto = d.id_producto
    WHERE d.precio_unitario <> i.precio_unitario;

    -- Alerta cuando el stock cruza el umbral mínimo de 50 unidades
    INSERT INTO dbo.AlertaStock (id_producto, stock_actual)
    SELECT i.id_producto, i.stock
    FROM inserted i
    JOIN deleted d ON d.id_producto = i.id_producto
    WHERE i.stock < 50 AND d.stock >= 50;
END;
GO

/* ---------------------------------------------------------------------
   3. Procedimientos almacenados
   --------------------------------------------------------------------- */
-- 3.1 Registrar una venta: valida, inserta cabecera y detalle y descuenta
--     stock en una sola transacción (todo o nada)
CREATE OR ALTER PROCEDURE dbo.usp_RegistrarVenta
    @id_sucursal INT,
    @id_producto INT,
    @cantidad    INT,
    @fecha       DATE = NULL,
    @id_venta    INT  = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
            DECLARE @precio DECIMAL(10,2), @stock INT;

            -- UPDLOCK evita que dos ventas simultáneas usen el mismo stock
            SELECT @precio = precio_unitario, @stock = stock
            FROM dbo.Producto WITH (UPDLOCK, HOLDLOCK)
            WHERE id_producto = @id_producto;

            IF @precio IS NULL
                THROW 50001, 'Producto inexistente.', 1;
            IF NOT EXISTS (SELECT 1 FROM dbo.Sucursal WHERE id_sucursal = @id_sucursal)
                THROW 50002, 'Sucursal inexistente.', 1;
            IF @cantidad IS NULL OR @cantidad <= 0
                THROW 50003, 'La cantidad debe ser positiva.', 1;
            IF @stock < @cantidad
                THROW 50004, 'Stock insuficiente para registrar la venta.', 1;

            INSERT INTO dbo.Venta (fecha_venta, id_sucursal, estado)
            VALUES (ISNULL(@fecha, CAST(GETDATE() AS DATE)), @id_sucursal, 'COMPLETADA');
            SET @id_venta = SCOPE_IDENTITY();

            INSERT INTO dbo.DetalleVenta (id_venta, id_producto, cantidad, precio_unitario, descuento)
            VALUES (@id_venta, @id_producto, @cantidad, @precio,
                    CASE WHEN @cantidad >= 20 THEN ROUND(@cantidad * @precio * 0.05, 2) ELSE 0 END);

            UPDATE dbo.Producto SET stock = stock - @cantidad
            WHERE id_producto = @id_producto;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

-- 3.2 Anular una venta: cambia el estado y devuelve el stock
CREATE OR ALTER PROCEDURE dbo.usp_AnularVenta
    @id_venta INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
            IF NOT EXISTS (SELECT 1 FROM dbo.Venta WHERE id_venta = @id_venta AND estado = 'COMPLETADA')
                THROW 50005, 'La venta no existe o ya está anulada.', 1;

            UPDATE dbo.Venta SET estado = 'ANULADA' WHERE id_venta = @id_venta;   -- dispara la auditoría

            UPDATE p SET p.stock = p.stock + d.cantidad
            FROM dbo.Producto p
            JOIN dbo.DetalleVenta d ON d.id_producto = p.id_producto
            WHERE d.id_venta = @id_venta;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

/* ---------------------------------------------------------------------
   4. Demostración de la automatización  (captura: 3 resultados)
   --------------------------------------------------------------------- */
DECLARE @v1 INT, @v2 INT;
DECLARE @pruebas TABLE (n INT, prueba VARCHAR(80), resultado NVARCHAR(300));

-- P1. Venta normal
EXEC dbo.usp_RegistrarVenta @id_sucursal = 1, @id_producto = 1, @cantidad = 5, @id_venta = @v1 OUTPUT;
INSERT @pruebas VALUES (1, 'Registrar venta válida (5 u. de Arroz)', CONCAT('OK - id_venta ', @v1));

-- P2. Stock insuficiente: el procedimiento debe rechazarla
BEGIN TRY
    EXEC dbo.usp_RegistrarVenta @id_sucursal = 1, @id_producto = 1, @cantidad = 999999;
    INSERT @pruebas VALUES (2, 'Rechazar venta sin stock suficiente', 'ERROR: se registró');
END TRY
BEGIN CATCH
    INSERT @pruebas VALUES (2, 'Rechazar venta sin stock suficiente',
                            CONCAT('OK - rechazada (', ERROR_NUMBER(), ': ', ERROR_MESSAGE(), ')'));
END CATCH

-- P3. Venta que deja el stock bajo el mínimo: el trigger genera una alerta
EXEC dbo.usp_RegistrarVenta @id_sucursal = 3, @id_producto = 18, @cantidad = 260, @id_venta = @v2 OUTPUT;
INSERT @pruebas VALUES (3, 'Alerta automática de stock bajo (Panetón)',
        CONCAT('Alertas generadas: ', (SELECT COUNT(*) FROM dbo.AlertaStock)));

-- P4. Anulación de las ventas de prueba: el trigger audita el cambio
EXEC dbo.usp_AnularVenta @v1;
EXEC dbo.usp_AnularVenta @v2;
INSERT @pruebas VALUES (4, 'Auditoría de anulaciones',
        CONCAT('Registros de auditoría: ', (SELECT COUNT(*) FROM dbo.AuditoriaVentas WHERE tabla = 'Venta')));

-- P5. Cambio de precio: el trigger lo audita
UPDATE dbo.Producto SET precio_unitario = precio_unitario + 0.10 WHERE id_producto = 2;
INSERT @pruebas VALUES (5, 'Auditoría de cambio de precio (Aceite)',
        CONCAT('Registros de auditoría: ', (SELECT COUNT(*) FROM dbo.AuditoriaVentas WHERE tabla = 'Producto')));

SELECT * FROM @pruebas ORDER BY n;
SELECT * FROM dbo.AuditoriaVentas ORDER BY id_auditoria;
SELECT a.*, p.nombre FROM dbo.AlertaStock a JOIN dbo.Producto p ON p.id_producto = a.id_producto;
GO

/* ---------------------------------------------------------------------
   5. Seguridad: roles por perfil y pruebas de permisos (captura)
   --------------------------------------------------------------------- */
USE BD_AndinaComercial;
IF USER_ID('u_operativo') IS NOT NULL DROP USER u_operativo;
IF USER_ID('u_auditor')   IS NOT NULL DROP USER u_auditor;
IF DATABASE_PRINCIPAL_ID('rol_operativo') IS NOT NULL DROP ROLE rol_operativo;
IF DATABASE_PRINCIPAL_ID('rol_auditor')   IS NOT NULL DROP ROLE rol_auditor;

CREATE ROLE rol_operativo;   -- personal de ventas: registra y anula ventas
CREATE ROLE rol_auditor;     -- control interno: solo lee auditoría y alertas
GRANT EXECUTE ON dbo.usp_RegistrarVenta TO rol_operativo;
GRANT EXECUTE ON dbo.usp_AnularVenta    TO rol_operativo;
GRANT SELECT  ON dbo.Producto           TO rol_operativo;
GRANT SELECT  ON dbo.Sucursal           TO rol_operativo;
GRANT SELECT  ON dbo.AuditoriaVentas    TO rol_auditor;
GRANT SELECT  ON dbo.AlertaStock        TO rol_auditor;

CREATE USER u_operativo WITHOUT LOGIN;  ALTER ROLE rol_operativo ADD MEMBER u_operativo;
CREATE USER u_auditor   WITHOUT LOGIN;  ALTER ROLE rol_auditor   ADD MEMBER u_auditor;
GO

USE DW_AndinaComercial;
IF USER_ID('u_analista') IS NOT NULL DROP USER u_analista;
IF DATABASE_PRINCIPAL_ID('rol_analista') IS NOT NULL DROP ROLE rol_analista;
CREATE ROLE rol_analista;    -- analistas BI / Power BI: solo lectura del modelo
GRANT SELECT ON dbo.FactVentas          TO rol_analista;
GRANT SELECT ON dbo.DimTiempo           TO rol_analista;
GRANT SELECT ON dbo.DimProducto         TO rol_analista;
GRANT SELECT ON dbo.DimSucursal         TO rol_analista;
GRANT SELECT ON dbo.vw_VentasAnaliticas TO rol_analista;
CREATE USER u_analista WITHOUT LOGIN;   ALTER ROLE rol_analista ADD MEMBER u_analista;
GO

-- Pruebas: cada una se ejecuta suplantando al usuario (EXECUTE AS)
DROP TABLE IF EXISTS #PruebasSeguridad;
CREATE TABLE #PruebasSeguridad (n INT, base VARCHAR(30), usuario SYSNAME, accion VARCHAR(80),
                                esperado VARCHAR(10), obtenido VARCHAR(10), cumple VARCHAR(3));
GO
USE BD_AndinaComercial;
BEGIN
    DECLARE @t TABLE (n INT, usuario SYSNAME, accion VARCHAR(80), sentencia NVARCHAR(400), esperado VARCHAR(10));
    INSERT @t VALUES
     (1, 'u_operativo', 'Consultar catálogo de productos', N'DECLARE @x INT; SELECT @x = COUNT(*) FROM dbo.Producto;',        'Permitido'),
     (2, 'u_operativo', 'Leer la auditoría',               N'DECLARE @x INT; SELECT @x = COUNT(*) FROM dbo.AuditoriaVentas;', 'Denegado'),
     (3, 'u_operativo', 'Borrar ventas directamente',      N'DELETE FROM dbo.Venta WHERE 1 = 0;',                              'Denegado'),
     (4, 'u_auditor',   'Leer la auditoría',               N'DECLARE @x INT; SELECT @x = COUNT(*) FROM dbo.AuditoriaVentas;', 'Permitido'),
     (5, 'u_auditor',   'Registrar una venta',             N'EXEC dbo.usp_RegistrarVenta 1, 1, 1;',                            'Denegado');
    DECLARE @i INT = 1, @u SYSNAME, @s NVARCHAR(400), @r VARCHAR(10);
    WHILE @i <= (SELECT MAX(n) FROM @t)
    BEGIN
        SELECT @u = usuario, @s = sentencia FROM @t WHERE n = @i;
        IF @u IS NOT NULL
        BEGIN
            EXECUTE AS USER = @u;              -- suplanta al usuario de prueba
            BEGIN TRY
                EXEC sp_executesql @s;
                SET @r = 'Permitido';
            END TRY
            BEGIN CATCH
                SET @r = 'Denegado';
            END CATCH
            REVERT;                            -- vuelve al usuario administrador
            INSERT INTO #PruebasSeguridad
            SELECT n, DB_NAME(), usuario, accion, esperado, @r,
                   CASE WHEN @r = esperado THEN 'Sí' ELSE 'No' END
            FROM @t WHERE n = @i;
        END
        SELECT @u = NULL, @i += 1;
    END
END
GO
USE DW_AndinaComercial;
BEGIN
    DECLARE @t TABLE (n INT, usuario SYSNAME, accion VARCHAR(80), sentencia NVARCHAR(400), esperado VARCHAR(10));
    INSERT @t VALUES
     (6, 'u_analista', 'Consultar la vista analítica', N'DECLARE @x INT; SELECT @x = COUNT(*) FROM dbo.vw_VentasAnaliticas;', 'Permitido'),
     (7, 'u_analista', 'Borrar la tabla de hechos',    N'DELETE FROM dbo.FactVentas WHERE 1 = 0;',                          'Denegado'),
     (8, 'u_analista', 'Ejecutar el ETL',              N'EXEC dbo.usp_ETL_CargarDW;',                                       'Denegado');
    DECLARE @i INT = 1, @u SYSNAME, @s NVARCHAR(400), @r VARCHAR(10);
    WHILE @i <= (SELECT MAX(n) FROM @t)
    BEGIN
        SELECT @u = usuario, @s = sentencia FROM @t WHERE n = @i;
        IF @u IS NOT NULL
        BEGIN
            EXECUTE AS USER = @u;              -- suplanta al usuario de prueba
            BEGIN TRY
                EXEC sp_executesql @s;
                SET @r = 'Permitido';
            END TRY
            BEGIN CATCH
                SET @r = 'Denegado';
            END CATCH
            REVERT;                            -- vuelve al usuario administrador
            INSERT INTO #PruebasSeguridad
            SELECT n, DB_NAME(), usuario, accion, esperado, @r,
                   CASE WHEN @r = esperado THEN 'Sí' ELSE 'No' END
            FROM @t WHERE n = @i;
        END
        SELECT @u = NULL, @i += 1;
    END
END
SELECT * FROM #PruebasSeguridad ORDER BY n;
GO

/* ---------------------------------------------------------------------
   6. Respaldo y recuperación con prueba real de restauración (captura)
      FULL -> DIFERENCIAL -> cambio marcador -> LOG -> RESTAURAR en otra BD
   --------------------------------------------------------------------- */
USE master;
ALTER DATABASE BD_AndinaComercial SET RECOVERY FULL;   -- necesario para respaldos de log
GO
DECLARE @dir NVARCHAR(500) = CAST(SERVERPROPERTY('InstanceDefaultBackupPath') AS NVARCHAR(500));
IF RIGHT(@dir, 1) <> N'\' SET @dir += N'\';
DECLARE @ts NVARCHAR(20) = FORMAT(SYSDATETIME(), 'yyyyMMdd_HHmmss');
DECLARE @full NVARCHAR(600) = @dir + N'BD_Andina_FULL_' + @ts + N'.bak',
        @diff NVARCHAR(600) = @dir + N'BD_Andina_DIFF_' + @ts + N'.bak',
        @log  NVARCHAR(600) = @dir + N'BD_Andina_LOG_'  + @ts + N'.trn';
DECLARE @t0 DATETIME2, @tFull INT, @tDiff INT, @tLog INT, @tRest INT, @marcador INT;
DECLARE @res TABLE (paso INT, operacion VARCHAR(60), archivo NVARCHAR(600), duracion_ms INT, detalle NVARCHAR(200));

SET @t0 = SYSDATETIME();
BACKUP DATABASE BD_AndinaComercial TO DISK = @full WITH INIT, CHECKSUM;
SET @tFull = DATEDIFF(MILLISECOND, @t0, SYSDATETIME());
INSERT @res VALUES (1, 'Respaldo COMPLETO', @full, @tFull, '');

SET @t0 = SYSDATETIME();
BACKUP DATABASE BD_AndinaComercial TO DISK = @diff WITH DIFFERENTIAL, INIT, CHECKSUM;
SET @tDiff = DATEDIFF(MILLISECOND, @t0, SYSDATETIME());
INSERT @res VALUES (2, 'Respaldo DIFERENCIAL', @diff, @tDiff, '');

-- Cambio "marcador" posterior al diferencial: solo el respaldo de log lo contiene
EXEC BD_AndinaComercial.dbo.usp_RegistrarVenta @id_sucursal = 5, @id_producto = 4, @cantidad = 3,
                                                @id_venta = @marcador OUTPUT;
EXEC BD_AndinaComercial.dbo.usp_AnularVenta @marcador;
INSERT @res VALUES (3, 'Cambio marcador posterior al diferencial', NULL, NULL,
                    CONCAT('Venta de prueba id ', @marcador, ' (registrada y anulada)'));

SET @t0 = SYSDATETIME();
BACKUP LOG BD_AndinaComercial TO DISK = @log WITH INIT, CHECKSUM;
SET @tLog = DATEDIFF(MILLISECOND, @t0, SYSDATETIME());
INSERT @res VALUES (4, 'Respaldo de LOG de transacciones', @log, @tLog, '');

-- Restaurar la cadena completa en una base nueva (no toca la original)
DECLARE @dataPath NVARCHAR(500) = (SELECT physical_name FROM sys.master_files WHERE database_id = DB_ID('BD_AndinaComercial') AND type = 0);
DECLARE @logPath  NVARCHAR(500) = (SELECT physical_name FROM sys.master_files WHERE database_id = DB_ID('BD_AndinaComercial') AND type = 1);
DECLARE @dataLog  SYSNAME       = (SELECT name FROM sys.master_files WHERE database_id = DB_ID('BD_AndinaComercial') AND type = 0);
DECLARE @logLog   SYSNAME       = (SELECT name FROM sys.master_files WHERE database_id = DB_ID('BD_AndinaComercial') AND type = 1);
DECLARE @carpeta  NVARCHAR(500) = LEFT(@dataPath, LEN(@dataPath) - CHARINDEX(N'\', REVERSE(@dataPath)) + 1);
DECLARE @newData  NVARCHAR(500) = @carpeta + N'BD_Andina_Restore.mdf',
        @newLog   NVARCHAR(500) = @carpeta + N'BD_Andina_Restore_log.ldf';

IF DB_ID('BD_AndinaComercial_Restore') IS NOT NULL
BEGIN
    ALTER DATABASE BD_AndinaComercial_Restore SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE BD_AndinaComercial_Restore;
END

SET @t0 = SYSDATETIME();
RESTORE DATABASE BD_AndinaComercial_Restore FROM DISK = @full
    WITH MOVE @dataLog TO @newData, MOVE @logLog TO @newLog, NORECOVERY, REPLACE, CHECKSUM;
RESTORE DATABASE BD_AndinaComercial_Restore FROM DISK = @diff WITH NORECOVERY, CHECKSUM;
RESTORE LOG      BD_AndinaComercial_Restore FROM DISK = @log  WITH RECOVERY, CHECKSUM;
SET @tRest = DATEDIFF(MILLISECOND, @t0, SYSDATETIME());

-- Verificación: mismos conteos y el cambio marcador presente
DECLARE @vOrig INT, @vRest INT, @dOrig INT, @dRest INT, @estadoMarcador VARCHAR(12);
SELECT @vOrig = COUNT(*) FROM BD_AndinaComercial.dbo.Venta;
SELECT @dOrig = COUNT(*) FROM BD_AndinaComercial.dbo.DetalleVenta;
EXEC sp_executesql N'SELECT @v = COUNT(*) FROM BD_AndinaComercial_Restore.dbo.Venta;
                     SELECT @d = COUNT(*) FROM BD_AndinaComercial_Restore.dbo.DetalleVenta;
                     SELECT @e = estado  FROM BD_AndinaComercial_Restore.dbo.Venta WHERE id_venta = @m;',
     N'@v INT OUTPUT, @d INT OUTPUT, @e VARCHAR(12) OUTPUT, @m INT',
     @vRest OUTPUT, @dRest OUTPUT, @estadoMarcador OUTPUT, @marcador;

INSERT @res VALUES (5, 'Restauración FULL + DIFF + LOG (RTO medido)', N'BD_AndinaComercial_Restore', @tRest,
                    CONCAT('Ventas ', @vOrig, ' vs ', @vRest, ' | Detalle ', @dOrig, ' vs ', @dRest,
                           ' | Marcador: ', ISNULL(@estadoMarcador, 'NO ENCONTRADO')));

SELECT * FROM @res ORDER BY paso;

-- Limpieza de la base de prueba
ALTER DATABASE BD_AndinaComercial_Restore SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
DROP DATABASE BD_AndinaComercial_Restore;
GO

/* ---------------------------------------------------------------------
   7. Jobs programados con SQL Server Agent (captura)
      - DataShield_ETL_Diario      : ETL todos los días 23:00
      - DataShield_Backup_Completo : respaldo completo diario 23:30
      - DataShield_Backup_Log      : respaldo de log cada 15 minutos (RPO = 15 min)
   --------------------------------------------------------------------- */
USE msdb;
DECLARE @agente NVARCHAR(60) = (SELECT TOP 1 status_desc FROM sys.dm_server_services
                                WHERE servicename LIKE N'SQL Server Agent%');
SELECT CAST(SERVERPROPERTY('Edition') AS NVARCHAR(100)) AS edicion,
       ISNULL(@agente, N'No disponible') AS estado_sql_server_agent;

BEGIN TRY
    IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'DataShield_ETL_Diario')
        EXEC dbo.sp_delete_job @job_name = N'DataShield_ETL_Diario';
    IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'DataShield_Backup_Completo')
        EXEC dbo.sp_delete_job @job_name = N'DataShield_Backup_Completo';
    IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'DataShield_Backup_Log')
        EXEC dbo.sp_delete_job @job_name = N'DataShield_Backup_Log';

    -- Job 1: ETL diario
    EXEC dbo.sp_add_job        @job_name = N'DataShield_ETL_Diario',
                               @description = N'Carga incremental del Data Warehouse (usp_ETL_CargarDW)';
    EXEC dbo.sp_add_jobstep    @job_name = N'DataShield_ETL_Diario', @step_name = N'Ejecutar ETL',
                               @subsystem = N'TSQL', @database_name = N'DW_AndinaComercial',
                               @command = N'EXEC dbo.usp_ETL_CargarDW;', @retry_attempts = 2, @retry_interval = 5;
    EXEC dbo.sp_add_jobschedule @job_name = N'DataShield_ETL_Diario', @name = N'Diario 23:00',
                               @freq_type = 4, @freq_interval = 1, @active_start_time = 230000;
    EXEC dbo.sp_add_jobserver  @job_name = N'DataShield_ETL_Diario', @server_name = N'(LOCAL)';

    -- Job 2: respaldo completo diario
    EXEC dbo.sp_add_job        @job_name = N'DataShield_Backup_Completo',
                               @description = N'Respaldo completo diario de BD_AndinaComercial';
    EXEC dbo.sp_add_jobstep    @job_name = N'DataShield_Backup_Completo', @step_name = N'BACKUP DATABASE',
                               @subsystem = N'TSQL', @database_name = N'master',
                               @command = N'DECLARE @f NVARCHAR(600) = CAST(SERVERPROPERTY(''InstanceDefaultBackupPath'') AS NVARCHAR(500))
     + N''\BD_Andina_FULL_'' + FORMAT(SYSDATETIME(), ''yyyyMMdd_HHmmss'') + N''.bak'';
BACKUP DATABASE BD_AndinaComercial TO DISK = @f WITH INIT, CHECKSUM;';
    EXEC dbo.sp_add_jobschedule @job_name = N'DataShield_Backup_Completo', @name = N'Diario 23:30',
                               @freq_type = 4, @freq_interval = 1, @active_start_time = 233000;
    EXEC dbo.sp_add_jobserver  @job_name = N'DataShield_Backup_Completo', @server_name = N'(LOCAL)';

    -- Job 3: respaldo de log cada 15 minutos
    EXEC dbo.sp_add_job        @job_name = N'DataShield_Backup_Log',
                               @description = N'Respaldo de log de transacciones cada 15 minutos (RPO 15 min)';
    EXEC dbo.sp_add_jobstep    @job_name = N'DataShield_Backup_Log', @step_name = N'BACKUP LOG',
                               @subsystem = N'TSQL', @database_name = N'master',
                               @command = N'DECLARE @f NVARCHAR(600) = CAST(SERVERPROPERTY(''InstanceDefaultBackupPath'') AS NVARCHAR(500))
     + N''\BD_Andina_LOG_'' + FORMAT(SYSDATETIME(), ''yyyyMMdd_HHmmss'') + N''.trn'';
BACKUP LOG BD_AndinaComercial TO DISK = @f WITH INIT, CHECKSUM;';
    EXEC dbo.sp_add_jobschedule @job_name = N'DataShield_Backup_Log', @name = N'Cada 15 minutos',
                               @freq_type = 4, @freq_interval = 1,
                               @freq_subday_type = 4, @freq_subday_interval = 15, @active_start_time = 0;
    EXEC dbo.sp_add_jobserver  @job_name = N'DataShield_Backup_Log', @server_name = N'(LOCAL)';

    SELECT j.name AS job, j.enabled AS habilitado, s.name AS programacion, j.description
    FROM dbo.sysjobs j
    JOIN dbo.sysjobschedules js ON js.job_id = j.job_id
    JOIN dbo.sysschedules s     ON s.schedule_id = js.schedule_id
    WHERE j.name LIKE N'DataShield%'
    ORDER BY j.name;

    -- Si el Agent está en ejecución, se lanza el ETL ahora para demostrarlo
    IF @agente = N'Running'
    BEGIN
        EXEC dbo.sp_start_job @job_name = N'DataShield_ETL_Diario';
        WAITFOR DELAY '00:00:30';
        SELECT TOP 5 j.name AS job, h.step_name,
               CASE h.run_status WHEN 1 THEN 'Exitoso' WHEN 0 THEN 'Falló' ELSE 'Otro' END AS estado,
               dbo.agent_datetime(h.run_date, h.run_time) AS fecha_ejecucion,
               h.run_duration AS duracion_hhmmss, LEFT(h.message, 150) AS mensaje
        FROM dbo.sysjobhistory h
        JOIN dbo.sysjobs j ON j.job_id = h.job_id
        WHERE j.name LIKE N'DataShield%'
        ORDER BY h.instance_id DESC;
    END
    ELSE
        SELECT N'SQL Server Agent no está en ejecución: los jobs quedaron creados pero no se ejecutarán. '
             + N'Inícielo en SQL Server Configuration Manager o use el Programador de tareas de Windows: '
             + N'schtasks /create /tn "DataShield_ETL" /sc daily /st 23:00 /tr "sqlcmd -S localhost -E -C -Q \"EXEC DW_AndinaComercial.dbo.usp_ETL_CargarDW\""'
               AS aviso;
END TRY
BEGIN CATCH
    SELECT N'No se pudieron crear los jobs: ' + ERROR_MESSAGE() AS aviso;
END CATCH
GO
