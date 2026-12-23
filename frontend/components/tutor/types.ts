export type Stage = "appear" | "wake" | "welcome" | "speak" | "invite";

export const STAGES: { id: Stage; label: string }[] = [
  { id: "appear", label: "Appears" },
  { id: "wake", label: "Wakes up" },
  { id: "welcome", label: "Welcomes" },
  { id: "speak", label: "Speaks" },
  { id: "invite", label: "Invites" },
];

export const WELCOME_TEXT =
  "Hey there! Welcome to Pranexa. What would you like to discover today?";

// Durations of the timed stages. "speak" ends when the speech ends.
export const STAGE_MS = { appear: 3200, wake: 3400, welcome: 3800 } as const;

// Estimated speaking time used when no audio is playing (muted or blocked).
export const SILENT_SPEECH_MS = 4800;

export type AudioState =
  | "pending" // nothing requested yet
  | "starting" // requested, waiting for the browser to confirm it started
  | "playing" // the browser reported onstart
  | "done"
  | "blocked" // the browser refused automatic speech
  | "muted"
  | "unsupported"
  | "error"; // speech was attempted and failed

export type FingerCurl = [number, number, number, number, number];

export type ArmPose = {
  shoulderX: number;
  shoulderY: number;
  shoulderZ: number;
  elbowX: number;
  elbowZ: number;
  wristX: number;
  wristZ: number;
  // thumb, index, middle, ring, pinky. 0 = straight, 1 = fully curled.
  curl: FingerCurl;
  spread: number;
  // Fast oscillation amplitude (waving) and slow oscillation (talking gestures).
  wave: number;
  sway: number;
};

export type Pose = {
  appear: number;
  glow: number;
  eyeOpen: number;
  smile: number;
  headYaw: number;
  headPitch: number;
  headRoll: number;
  lookX: number;
  lookY: number;
  follow: number;
  armL: ArmPose;
  armR: ArmPose;
};

// Shared between the sequence controller (React) and the render loop (Three.js).
export type TutorAnim = {
  stage: Stage;
  stageStart: number;
  speaking: boolean;
  lastBoundary: number;
  staticPose: boolean;
};
