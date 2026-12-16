/// Shared application state, cloned into every handler.
///
/// Keep it cheap to clone: wrap heavy members in `Arc`.
#[derive(Debug, Clone, Default)]
pub struct AppState {}
