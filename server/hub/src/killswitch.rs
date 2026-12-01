//! An operator can pause client traffic on this hub for maintenance.
use axum::{
    extract::Request,
    http::StatusCode,
    middleware::Next,
    response::{IntoResponse, Response},
};

pub(crate) async fn admit(request: Request, next: Next) -> Response {
    if request.uri().path().starts_with("/v1/") && !request.uri().path().starts_with("/v1/admin/") {
        StatusCode::SERVICE_UNAVAILABLE.into_response()
    } else {
        next.run(request).await
    }
}
