use crate::{
    AppState,
    error::{ApiError, Result},
};
use axum::{
    extract::FromRequestParts,
    http::{StatusCode, request::Parts},
};
use sha2::{Digest, Sha256};
use uuid::Uuid;

#[derive(Clone, Copy)]
pub struct Auth(pub Uuid);

pub fn digest(token: &str) -> String {
    format!("{:x}", Sha256::digest(token.as_bytes()))
}

impl FromRequestParts<AppState> for Auth {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, state: &AppState) -> Result<Self> {
        let token = parts
            .headers
            .get("authorization")
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .ok_or(ApiError(StatusCode::UNAUTHORIZED, "Bearer token required"))?;
        let id = sqlx::query_scalar::<_, Uuid>("SELECT id FROM users WHERE token_hash = $1")
            .bind(digest(token))
            .fetch_optional(&state.db)
            .await?
            .ok_or(ApiError(StatusCode::UNAUTHORIZED, "invalid token"))?;
        Ok(Self(id))
    }
}

pub fn validate_text(value: &str, max: usize) -> Result<()> {
    if value.trim().is_empty() || value.chars().count() > max {
        return Err(ApiError::invalid("text is empty or too long"));
    }
    // Valid in JSON, impossible in a PostgreSQL text column. Refused here, or the
    // failed insert would answer 503 "retry later" to a request that can never work.
    if value.contains('\0') {
        return Err(ApiError::invalid("text must not contain NUL"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unicode_limit_is_characters_not_bytes() {
        assert!(validate_text(&"🦀".repeat(2000), 2000).is_ok());
        assert!(validate_text(&"🦀".repeat(2001), 2000).is_err());
        assert!(validate_text(" \n ", 2000).is_err());
    }
    #[test]
    fn nul_is_refused_because_postgres_cannot_store_it() {
        assert!(validate_text("a\0b", 2000).is_err());
    }
}
