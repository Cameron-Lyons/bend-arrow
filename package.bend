import Base
import ./src/arrow.bend as Arrow
import ./src/db.bend as DB
import ./src/parquet.bend as Parquet
import ./src/sql.bend as SQL
import ./src/table.bend as Table
import ./src/store.bend as Store
import ./src/store_codec.bend as StoreCodec
import ./src/catalog.bend as Catalog
import ./src/catalog_meta.bend as CatalogMeta
import ./src/posix_store.bend as PosixStore

def version() -> String:
  "1.0.0"
