import { JogMixer } from "./jog";
import { send } from "./ptzflow";

/** The one joystick mixer shared by dials and hold-to-move keys, so pressing two at once combines them. */
export const mixer = new JogMixer(
	(pan, tilt, zoom) => send("jog", pan.toFixed(3), tilt.toFixed(3), zoom.toFixed(3)),
	() => send("jog", "stop"),
);
