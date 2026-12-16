//! Pairing agent for the headless Pi.

use bluer::{
    Session,
    agent::{Agent, AgentHandle},
};

/// Registers a default agent with no callbacks. bluer derives the BlueZ IO
/// capability from which callbacks are set; with none it is
/// `NoInputNoOutput`, so phones bond with "Just Works" (no passkey) and the
/// kernel confirms such pairings without asking user space.
///
/// Drop the returned handle to unregister the agent.
pub async fn register(session: &Session) -> bluer::Result<AgentHandle> {
    session
        .register_agent(Agent {
            request_default: true,
            ..Default::default()
        })
        .await
}
