//! The Act I curtain (`src/pages/` game content): the UI's response to `ActEnded`. By the time
//! it shows, the world has crossed into Act II; `build_ui` opens
//! `CurtainState` on the event, which pauses the simulation, so the world holds still while the player
//! watches. While it is open `build_ui` routes here instead of to the play screen.
//!
//! The curtain is a scene (`shelter.zig`): inside the shelter at the fire, the others walking
//! up out of the snow and their faces coming into the light, then `The shelter stands.` and
//! `You are no longer alone.` `CONTINUE \u{2192}` fades out; in the dark the curtain closes,
//! restoring the prior pause state, and the play page comes up again over the live world, now in
//! Act II. In the demo (`Resources.demo`) the thank-you comes up instead, and the run ends
//! there.
//! `REPLAY` starts the scene over, and a click on the scene skips to its end.

const ha = @import("ha");

const uic = ha.ui_client;

const t = @import("./templates/root.zig");
const shelter = @import("./shelter.zig");

/// The scene's root id. Its clock (`SceneState`) is on that root, so the scene plays from its
/// first frame whenever the curtain opens, and no other scene is acquired while it builds.
pub const root_id = "act_one_end";

pub fn ui_act_one_end(ctx: *uic.UiCtx) !uic.Trees {
    const clock = &uic.rootState(ctx, root_id, uic.UiState.SceneState).seconds;
    clock.* += ctx.res.time.real_dt;

    const cells = shelter.compose(clock.*);
    const s = try t.scene(ctx, root_id, .{
        .cells = &cells,
        .caption = shelter.caption,
        .caption_s = clock.* - shelter.caption_s,
        .go = "CONTINUE \u{2192}",
    });
    if (s.skip) clock.* = @max(clock.*, shelter.played_s);
    if (s.replay) clock.* = 0;
    // The demo ends here, on the thank-you; the game goes on, in Act II, on the play page.
    if (s.go) ctx.inner.session.fade.to(if (ctx.res.demo) .thanks else .act_two);
    return try uic.oneRoot(ctx.arena, s.root);
}

/// Open the thank-you, which plays from its first frame, the run held still behind it.
pub fn openThanks(ctx: *uic.UiCtx) void {
    ctx.inner.session.route = .thanks;
}
