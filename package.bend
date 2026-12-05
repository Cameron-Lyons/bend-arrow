import Base
import ./src/arrow.bend as Arrow
import ./src/db.bend as DB
import ./src/parquet.bend as Parquet
import ./src/sql.bend as SQL
import ./src/table.bend as Table
import ./src/store.bend as Store
import ./src/catalog.bend as Catalog

def version() -> String:
  "0.2.0"
