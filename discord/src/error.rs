use axum::{
    Json,
    http::StatusCode,
    response::{IntoResponse, Response},
};
use serde_json::json;

pub type Result<T> = std::result::Result<T, ApiError>;

#[derive(Debug)]
pub struct ApiError(pub StatusCode, pub &'static str);

impl ApiError {
    pub fn invalid(message: &'static str) -> Self {
        Self(StatusCode::UNPROCESSABLE_ENTITY, message)
    }
    pub fn missing() -> Self {
        Self(StatusCode::NOT_FOUND, "resource not found")
    }
    pub fn forbidden() -> Self {
        Self(StatusCode::FORBIDDEN, "role does not permit this action")
    }
    pub fn unavailable() -> Self {
        Self(
            StatusCode::SERVICE_UNAVAILABLE,
            "temporary dependency failure; retry later",
        )
    }
}
impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error": self.1}))).into_response()
    }
}
impl From<sqlx::Error> for ApiError {
    fn from(e: sqlx::Error) -> Self {
        match &e {
            sqlx::Error::RowNotFound => Self::missing(),
            sqlx::Error::Database(db) if db.is_unique_violation() => {
                Self(StatusCode::CONFLICT, "resource already exists")
            }
            _ => {
                tracing::error!(error = %e, "database operation failed");
                Self::unavailable()
            }
        }
    }
}
impl From<redis::RedisError> for ApiError {
    fn from(e: redis::RedisError) -> Self {
        tracing::warn!(error = %e, "redis operation failed");
        Self::unavailable()
    }
}
