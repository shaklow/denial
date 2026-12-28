//! One interactive workspace swipe in progress.
//!
//! The gesture recognizer reports finger travel along the locked axis. This
//! state turns that travel into a bounded `0..1` progress toward the adjacent
//! workspace and decides, on release, whether the swipe commits or returns.

/// How much of the output must be crossed for a slow release to commit.
const COMMIT_PROGRESS: f64 = 0.5;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct WorkspaceSwipe {
    pub(super) monitor_id: i64,
    pub(super) from_workspace: u8,
    pub(super) to_workspace: u8,
    pub(super) extent: f64,
    pub(super) travel: f64,
    pub(super) progress: f64,
}

impl WorkspaceSwipe {
    pub(super) fn begin(
        monitor_id: i64,
        from_workspace: u8,
        to_workspace: u8,
        extent: f64,
        initial_travel: f64,
    ) -> Option<Self> {
        if !initial_travel.is_finite() || !extent.is_finite() || extent <= 0.0 {
            return None;
        }
        let mut swipe = Self {
            monitor_id,
            from_workspace,
            to_workspace,
            extent,
            travel: 0.0,
            progress: 0.0,
        };
        swipe.update(initial_travel);
        Some(swipe)
    }

    /// Adds finger travel along the swipe axis and returns the new progress.
    pub(super) fn update(&mut self, delta: f64) -> f64 {
        if !delta.is_finite() {
            return self.progress;
        }
        self.travel = (self.travel + delta).max(0.0);
        self.progress = (self.travel / self.extent).clamp(0.0, 1.0);
        self.progress
    }

    /// Whether releasing at the current position commits to `to_workspace`.
    /// `projected_travel` is the recognizer's total travel including the
    /// release velocity, so a quick flick can commit before half the output.
    pub(super) fn commits_on_release(&self, cancelled: bool, projected_travel: f64) -> bool {
        if cancelled {
            return false;
        }
        let projected = if projected_travel.is_finite() {
            (projected_travel / self.extent).clamp(0.0, 1.0)
        } else {
            self.progress
        };
        self.progress >= COMMIT_PROGRESS || projected >= COMMIT_PROGRESS
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn swipe_progress_is_bounded_and_flicks_can_commit_before_half() {
        let mut swipe = WorkspaceSwipe::begin(1, 2, 3, 1000.0, 80.0).expect("swipe");
        assert!((swipe.progress - 0.08).abs() < 1e-9);
        assert!(!swipe.commits_on_release(false, 80.0));
        assert!(swipe.commits_on_release(false, 520.0));
        assert!(!swipe.commits_on_release(true, 900.0));

        swipe.update(600.0);
        assert!(swipe.commits_on_release(false, 600.0));
        swipe.update(1000.0);
        assert_eq!(swipe.progress, 1.0);
        swipe.update(-5000.0);
        assert_eq!(swipe.progress, 0.0);
    }
}
