import type { ArmPose, FingerCurl, Pose, Stage } from "./types";

const clamp01 = (v: number) => Math.min(1, Math.max(0, v));
const smooth = (v: number) => {
  const x = clamp01(v);
  return x * x * (3 - 2 * x);
};
const between = (t: number, from: number, to: number) =>
  smooth((t - from) / (to - from));

const REST_CURL: FingerCurl = [0.3, 0.32, 0.34, 0.38, 0.44];
const OPEN_CURL: FingerCurl = [0.05, 0.04, 0.03, 0.05, 0.1];
const POINT_CURL: FingerCurl = [0.75, 0.0, 0.95, 1, 1];

function arm(overrides: Partial<ArmPose> = {}): ArmPose {
  const merged: ArmPose = {
    shoulderX: -0.04,
    shoulderY: 0,
    shoulderZ: 0.16,
    elbowX: -0.35,
    elbowZ: 0.16,
    wristX: 0,
    wristZ: 0,
    curl: REST_CURL,
    spread: 0.1,
    wave: 0,
    sway: 0,
    ...overrides,
  };
  // Copy so the eased pose never mutates the shared constants.
  return { ...merged, curl: [...merged.curl] as FingerCurl };
}

// Poses are authored for the arm on the right of the screen (+x). The other
// arm is the mirror image.
function mirror(p: ArmPose): ArmPose {
  return {
    ...p,
    curl: [...p.curl] as FingerCurl,
    shoulderY: -p.shoulderY,
    shoulderZ: -p.shoulderZ,
    elbowZ: -p.elbowZ,
    wristZ: -p.wristZ,
  };
}

export function createRestPose(): Pose {
  return {
    appear: 0,
    glow: 1,
    eyeOpen: 0,
    smile: 0,
    headYaw: 0,
    headPitch: 0.2,
    headRoll: 0,
    lookX: 0,
    lookY: 0,
    follow: 0,
    armL: mirror(arm()),
    armR: arm(),
  };
}

export function computeTarget(stage: Stage, t: number, now: number): Pose {
  const base = createRestPose();

  switch (stage) {
    case "appear": {
      return {
        ...base,
        appear: between(t, 0.1, 2.7),
        glow: 1,
        headPitch: 0.2,
      };
    }

    case "wake": {
      // Eyes stay shut, open slowly, blink once, then open fully.
      let eyeOpen = 0;
      if (t > 0.7) eyeOpen = 0.55 * between(t, 0.7, 1.5);
      if (t > 1.6) eyeOpen = 0.55 * (1 - between(t, 1.6, 1.8));
      if (t > 1.85) eyeOpen = between(t, 1.85, 2.4);

      const toStudent = between(t, 1.7, 2.4);
      return {
        ...base,
        appear: 1,
        glow: 0.6,
        eyeOpen,
        headPitch: 0.2 * (1 - between(t, 0.5, 1.8)),
        headYaw: -0.34 * (1 - toStudent),
        lookX: -0.7 * (1 - toStudent),
        lookY: -0.2 * (1 - toStudent),
        smile: 0.9 * between(t, 2.3, 3.0),
        follow: toStudent,
      };
    }

    case "welcome": {
      const raised = t > 0.1 && t < 3.15;
      const waving = t > 0.8 && t < 3.0;
      return {
        ...base,
        appear: 1,
        glow: 0.5,
        eyeOpen: 1,
        smile: 1,
        headRoll: 0.07,
        headYaw: 0.06,
        follow: 1,
        armR: raised
          ? arm({
              shoulderX: -0.12,
              shoulderZ: 1.95,
              elbowX: -0.1,
              elbowZ: 0.95,
              curl: OPEN_CURL,
              spread: 0.85,
              wave: waving ? 1 : 0,
            })
          : arm(),
        armL: mirror(arm({ sway: 0.3 })),
      };
    }

    case "speak": {
      return {
        ...base,
        appear: 1,
        glow: 0.5,
        eyeOpen: 1,
        smile: 0.8,
        headYaw: Math.sin(now * 0.9) * 0.06,
        headPitch: Math.sin(now * 1.7) * 0.035,
        headRoll: Math.sin(now * 0.7) * 0.03,
        follow: 1,
        armR: arm({
          shoulderX: -0.3,
          shoulderZ: 0.55,
          elbowX: -0.5,
          elbowZ: 0.85,
          curl: OPEN_CURL,
          spread: 0.5,
          sway: 1,
        }),
        armL: mirror(
          arm({
            shoulderX: -0.2,
            shoulderZ: 0.4,
            elbowX: -0.45,
            elbowZ: 0.55,
            curl: [0.15, 0.12, 0.14, 0.18, 0.25],
            spread: 0.3,
            sway: 0.6,
          }),
        ),
      };
    }

    case "invite": {
      // The head alternates between the two options (Explore on the left,
      // Start Learning on the right) while each hand points at its option.
      const glanceRight = Math.floor(now / 2.6) % 2 === 1;
      const side = glanceRight ? 1 : -1;
      const pointing = arm({
        shoulderX: -0.15,
        shoulderZ: 0.72,
        elbowX: -0.2,
        elbowZ: 0.3,
        wristZ: 0.1,
        curl: POINT_CURL,
        spread: 0.3,
        sway: 0.5,
      });
      return {
        ...base,
        appear: 1,
        glow: 0.55,
        eyeOpen: 1,
        smile: 1,
        headYaw: side * 0.26,
        headPitch: 0.04,
        headRoll: -side * 0.04,
        lookX: side * 0.8,
        lookY: -0.15,
        follow: 0.25,
        armR: pointing,
        armL: mirror(pointing),
      };
    }
  }
}

type Numeric = number | Numeric[] | { [key: string]: Numeric };

function damp(cur: Numeric, target: Numeric, lambda: number, dt: number) {
  const k = 1 - Math.exp(-lambda * dt);
  if (Array.isArray(cur) && Array.isArray(target)) {
    for (let i = 0; i < cur.length; i++) {
      cur[i] = (cur[i] as number) + ((target[i] as number) - (cur[i] as number)) * k;
    }
    return;
  }
  const c = cur as { [key: string]: Numeric };
  const t = target as { [key: string]: Numeric };
  for (const key of Object.keys(c)) {
    const cv = c[key];
    const tv = t[key];
    if (typeof cv === "number" && typeof tv === "number") {
      c[key] = cv + (tv - cv) * k;
    } else {
      damp(cv, tv, lambda, dt);
    }
  }
}

// Eases the current pose toward the target. Faces move faster than arms.
export function dampPose(cur: Pose, target: Pose, dt: number, snap = false) {
  if (snap) {
    Object.assign(cur, structuredClone(target));
    return;
  }
  const { armL, armR, ...face } = cur;
  const { armL: tArmL, armR: tArmR, ...tFace } = target;
  damp(face as unknown as Numeric, tFace as unknown as Numeric, 9, dt);
  Object.assign(cur, face);
  damp(armL as unknown as Numeric, tArmL as unknown as Numeric, 4.5, dt);
  damp(armR as unknown as Numeric, tArmR as unknown as Numeric, 4.5, dt);
  // These are driven by time, not eased.
  cur.appear = target.appear;
  cur.glow = target.glow;
}
