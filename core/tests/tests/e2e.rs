//! The end-to-end tests, one module per file: a real hub and real clients over HTTP (README.md).

mod app_version;
mod audit_groups;
mod audit_sessions;
mod backup_auth;
mod bindings;
mod blobs;
mod flows;
mod found;
mod fuzz_corpus;
mod groups;
mod handover;
mod media;
mod migration;
mod multi_device;
mod ohttp;
mod own_device_cleanup;
mod pins;
mod probe;
mod push;
mod relay;
mod request_flood;
mod requests;
mod restore;
mod review;
mod robustness;
mod routes;
mod scenarios;
mod sealed;
mod security;
mod send_once;
mod sessions;
mod simulation;
mod storage;

mod live_upgrade;
mod turns;
