import streamDeck from "@elgato/streamdeck";

import { PTZDialAction } from "./actions/dial";
import { FocusAction, MoveAction, NudgeAction, PowerAction, PresetAction, SceneAction, StopAction, TrackingAction } from "./actions/keys";

streamDeck.logger.setLevel("info");

streamDeck.actions.registerAction(new SceneAction());
streamDeck.actions.registerAction(new PresetAction());
streamDeck.actions.registerAction(new MoveAction());
streamDeck.actions.registerAction(new TrackingAction());
streamDeck.actions.registerAction(new StopAction());
streamDeck.actions.registerAction(new FocusAction());
streamDeck.actions.registerAction(new PowerAction());
streamDeck.actions.registerAction(new NudgeAction());
streamDeck.actions.registerAction(new PTZDialAction());

streamDeck.connect();
