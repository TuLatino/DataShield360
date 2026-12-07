# DataShield 360

Ecosistema de datos seguro e inteligente para **Distribuidora Andina Comercial S.A.C.**: una solución de Inteligencia de Negocios (SQL Server + Power BI) y una solución Big Data (Apache Spark), evaluadas con experimentos reproducibles.

Proyecto final del curso **Base de Datos Avanzadas y Big Data (CIIN1487R)**, Universidad Privada del Norte, período 2026-2.
Autor: Rodrigo Flores Cano (N00491547). Trabajo individual.

## Contenido

| Carpeta | Contenido |
|---|---|
| `01_BD_Transaccional/` | `bd_transaccional.sql`: base OLTP de 4 tablas y datos de prueba (≈ 17 mil ventas, 43 mil líneas) |
| `03_DataWarehouse_ETL/` | `dw_etl.sql`: Data Warehouse en estrella (1 hechos + 3 dimensiones), ETL incremental v3, ejecución y validación |
| `05_Automatizacion_Seguridad/` | Procedimientos, triggers de auditoría y alertas, roles, respaldo/restauración y jobs de SQL Server Agent |
| `06_Experimentos/` | `06_experimentos_bi.sql` (EXP-01 y EXP-02) y `experimentos_bigdata_spark.ipynb` (EXP-03 a EXP-06) |
| `04_PySpark/` | Notebook de la prueba de viabilidad de la evaluación parcial |
| `resultados/` | Mediciones, resúmenes, entorno, gráficos y capturas de ejecución |
| `dashboard/` | Archivo de Power BI (`Grupodeuno_Dashboard.pbix`) |
| `docs/` | Informe final, informe de medición, informe de la EP y diagramas |

## Requisitos

- SQL Server 2016 o superior (probado en SQL Server 2022 Express) con un usuario **sysadmin**. En ediciones con SQL Server Agent los jobs se ejecutan solos; en Express el ETL se programa con el Programador de tareas de Windows:
  `schtasks /create /tn "DataShield_ETL_Diario" /sc daily /st 23:00 /rl highest /f /tr "sqlcmd -S localhost -E -C -Q \"EXEC DW_AndinaComercial.dbo.usp_ETL_CargarDW\""`
- SQL Server Management Studio (SSMS).
- Power BI Desktop (Windows).
- Una cuenta de Google para ejecutar el notebook en Google Colab (Spark 3.5.3 se instala solo).

## Cómo reproducir

1. En SSMS, ejecutar en orden (F5): `01_BD_Transaccional/bd_transaccional.sql`, `03_DataWarehouse_ETL/dw_etl.sql` y `05_Automatizacion_Seguridad/05_automatizacion_seguridad.sql`.
2. Abrir `dashboard/Grupodeuno_Dashboard.pbix` y pulsar **Actualizar** (servidor `localhost`, base `DW_AndinaComercial`).
3. Ejecutar `06_Experimentos/06_experimentos_bi.sql`. Las mediciones quedan en `DW_AndinaComercial.dbo.ExpResultados`.
4. Subir `06_Experimentos/experimentos_bigdata_spark.ipynb` a Google Colab y usar **Entorno de ejecución → Ejecutar todas** (10–20 minutos). Descarga `resultados_exp.zip`.

Todos los generadores usan la **semilla 42**, por lo que los datos y los resultados de negocio son idénticos en cada ejecución; solo varían los tiempos.

## Experimentos

| ID | Solución | Qué se compara |
|---|---|---|
| EXP-01 | BI | Misma consulta sobre el modelo transaccional vs el Data Warehouse, con caché fría y caliente |
| EXP-02 | BI | ETL: carga completa vs incremental (sin datos y con 500 ventas nuevas) |
| EXP-03 | Big Data | Escalabilidad de Spark de 42 290 a 4 000 000 registros |
| EXP-04 | Big Data | Particiones de shuffle: 2, 8, 32 y 200 |
| EXP-05 | Big Data | CSV vs Parquet vs Parquet particionado por año/mes |
| EXP-06 | Comparativo | Spark vs pandas con el mismo flujo y las mismas escalas |

## Datos y privacidad

Los datos son **simulados y de autoría propia**; no contienen datos personales. El modelo analiza ventas por sucursal y producto.

## Licencia

Código bajo licencia MIT. Datos generados bajo CC BY 4.0.
