//! How each protocol or library is spoken. An adapter may serve several
//! engines ([`crate::engines`]).

pub(crate) mod duckdb;
pub(crate) mod mysql;
mod mysql_describe;
pub(crate) mod postgres;
pub(crate) mod sqlite;
