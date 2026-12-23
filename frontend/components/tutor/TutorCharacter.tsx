"use client";

import { useFrame } from "@react-three/fiber";
import { useEffect, useRef, useState, type RefObject } from "react";
import * as THREE from "three";
import { Arm, type ArmHandle } from "./Arm";
import { createTutorMaterials, updateMaterials } from "./materials";
import { Mouth, type MouthHandle } from "./Mouth";
import { computeTarget, createRestPose, dampPose } from "./poses";
import type { Pose, TutorAnim } from "./types";

const clamp = (v: number, min: number, max: number) =>
  Math.min(max, Math.max(min, v));

function makeGlowTexture(inner: string, outer: string) {
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 256;
  const ctx = canvas.getContext("2d")!;
  const gradient = ctx.createRadialGradient(128, 128, 0, 128, 128, 128);
  gradient.addColorStop(0, inner);
  gradient.addColorStop(0.45, outer);
  gradient.addColorStop(1, "rgba(0,0,0,0)");
  ctx.fillStyle = gradient;
  ctx.fillRect(0, 0, 256, 256);
  return new THREE.CanvasTexture(canvas);
}

function makeTorsoGeometry() {
  const profile = new THREE.SplineCurve(
    [
      [0.0, -1.5],
      [0.2, -1.46],
      [0.38, -1.3],
      [0.5, -1.0],
      [0.58, -0.6],
      [0.63, -0.15],
      [0.66, 0.2],
      [0.62, 0.45],
      [0.46, 0.66],
      [0.26, 0.76],
      [0.0, 0.8],
    ].map(([r, y]) => new THREE.Vector2(r, y)),
  ).getPoints(48);
  const torso = new THREE.LatheGeometry(profile, 64);
  // A navy chest panel that only covers the front of the torso.
  const panelPoints = profile
    .filter((p) => p.y > -0.95 && p.y < 0.3)
    .map((p) => new THREE.Vector2(p.x + 0.014, p.y));
  const panel = new THREE.LatheGeometry(panelPoints, 40, -0.95, 1.9);
  return { torso, panel };
}

export default function TutorCharacter({
  anim,
}: {
  anim: RefObject<TutorAnim>;
}) {
  const [materials] = useState(createTutorMaterials);
  const [{ torso, panel }] = useState(makeTorsoGeometry);
  const [auraTexture] = useState(() =>
    makeGlowTexture("rgba(139,92,246,0.7)", "rgba(67,56,202,0.22)"),
  );
  const [coolTexture] = useState(() =>
    makeGlowTexture("rgba(34,211,238,0.5)", "rgba(14,116,144,0.14)"),
  );

  useEffect(() => {
    return () => {
      materials.dispose();
      torso.dispose();
      panel.dispose();
      auraTexture.dispose();
      coolTexture.dispose();
    };
  }, [materials, torso, panel, auraTexture, coolTexture]);

  const pose = useRef<Pose>(createRestPose());
  const mouthLevel = useRef(0);
  const blink = useRef({ start: -10, next: 0 });

  const root = useRef<THREE.Group>(null);
  const body = useRef<THREE.Group>(null);
  const head = useRef<THREE.Group>(null);
  const eyes = useRef<(THREE.Group | null)[]>([null, null]);
  const irises = useRef<(THREE.Group | null)[]>([null, null]);
  const brows = useRef<(THREE.Mesh | null)[]>([null, null]);
  const halo = useRef<THREE.Mesh>(null);
  const scan = useRef<THREE.Mesh>(null);
  const scanMaterial = useRef<THREE.MeshBasicMaterial>(null);
  const aura = useRef<THREE.MeshBasicMaterial>(null);
  const cool = useRef<THREE.MeshBasicMaterial>(null);
  const floor = useRef<THREE.MeshBasicMaterial>(null);
  const armLeft = useRef<ArmHandle>(null);
  const armRight = useRef<ArmHandle>(null);
  const mouth = useRef<MouthHandle>(null);

  useFrame((state, delta) => {
    const dt = Math.min(delta, 0.05);
    const a = anim.current;
    const now = performance.now() / 1000;
    const p = pose.current;

    dampPose(p, computeTarget(a.stage, now - a.stageStart, now), dt, a.staticPose);

    // Blinks happen at random intervals once the eyes are open.
    const b = blink.current;
    if (now > b.next && p.eyeOpen > 0.9) {
      b.start = now;
      b.next = now + 2.4 + Math.random() * 3;
    }
    const blinkAmount = clamp((now - b.start) / 0.18, 0, 1);
    const blinkClose = blinkAmount < 1 ? Math.sin(blinkAmount * Math.PI) : 0;
    const open = Math.max(0.05, p.eyeOpen * (1 - 0.95 * blinkClose) * (1 - 0.14 * p.smile));

    // Approximate mouth movement: a syllable-like rhythm plus a pulse on each
    // word boundary when the browser reports them. It is not phoneme lip-sync.
    let mouthTarget = 0;
    if (a.speaking) {
      const syllable =
        Math.abs(Math.sin(now * 9.2)) * (0.55 + 0.45 * Math.sin(now * 2.7 + 1));
      mouthTarget = 0.12 + 0.5 * syllable;
      const sinceWord = now - a.lastBoundary;
      if (sinceWord < 0.16) {
        mouthTarget = Math.max(mouthTarget, 0.9 * (1 - sinceWord / 0.16));
      }
    }
    mouthLevel.current +=
      (mouthTarget - mouthLevel.current) * (1 - Math.exp(-20 * dt));
    mouth.current?.(mouthLevel.current, p.smile);

    const pointer = state.pointer;
    const follow = p.follow;
    head.current?.rotation.set(
      p.headPitch - pointer.y * 0.16 * follow,
      p.headYaw + pointer.x * 0.3 * follow,
      p.headRoll,
    );
    const lookX = clamp(p.lookX + pointer.x * 0.9 * follow, -1, 1);
    const lookY = clamp(p.lookY + pointer.y * 0.7 * follow, -1, 1);
    for (let i = 0; i < 2; i++) {
      const eye = eyes.current[i];
      const iris = irises.current[i];
      if (eye) eye.scale.y = open;
      if (iris) iris.position.set(lookX * 0.045, lookY * 0.04, 0);
      const brow = brows.current[i];
      if (brow) {
        brow.position.y = 0.38 + 0.02 * p.smile + 0.04 * mouthLevel.current + 0.03 * p.eyeOpen;
      }
    }

    armLeft.current?.apply(p.armL, now);
    armRight.current?.apply(p.armR, now);

    if (root.current) {
      root.current.position.y = Math.sin(now * 1.15) * 0.05 - (1 - p.appear) * 0.35;
      root.current.scale.setScalar(0.92 + 0.08 * p.appear);
      root.current.rotation.y = pointer.x * 0.1 * follow;
    }
    if (body.current) {
      const breath = Math.sin(now * 1.6) * 0.008;
      body.current.scale.set(1 + breath, 1 + breath * 0.5, 1 + breath);
    }
    if (halo.current) halo.current.rotation.z = now * 0.25;

    updateMaterials(materials, p.appear, p.glow, p.smile, mouthLevel.current);

    if (aura.current) aura.current.opacity = (0.32 + 0.35 * p.glow) * p.appear;
    if (cool.current) cool.current.opacity = (0.2 + 0.25 * p.glow) * p.appear;
    if (floor.current) floor.current.opacity = 0.6 * p.appear;

    // A bright ring sweeps up the body while the tutor materializes.
    if (scan.current && scanMaterial.current) {
      const sweeping = a.stage === "appear" && !a.staticPose;
      const progress = clamp((now - a.stageStart) / 2.8, 0, 1);
      scan.current.visible = sweeping;
      scan.current.position.y = -1.7 + progress * 4.3;
      scanMaterial.current.opacity = Math.sin(progress * Math.PI) * 0.75;
    }
  });

  const m = materials;
  return (
    <group>
      <mesh position={[0, 0.4, -1.4]}>
        <planeGeometry args={[9, 9]} />
        <meshBasicMaterial
          ref={aura}
          map={auraTexture}
          transparent
          depthWrite={false}
          blending={THREE.AdditiveBlending}
        />
      </mesh>
      <mesh position={[0.6, 1.2, -1.2]}>
        <planeGeometry args={[6, 6]} />
        <meshBasicMaterial
          ref={cool}
          map={coolTexture}
          transparent
          depthWrite={false}
          blending={THREE.AdditiveBlending}
        />
      </mesh>
      <mesh position={[0, -1.95, 0]} rotation={[-Math.PI / 2, 0, 0]}>
        <planeGeometry args={[4.5, 4.5]} />
        <meshBasicMaterial
          ref={floor}
          map={coolTexture}
          transparent
          depthWrite={false}
          blending={THREE.AdditiveBlending}
        />
      </mesh>

      <group ref={root}>
        <group ref={body}>
          <mesh geometry={torso} material={m.pearl} />
          <mesh geometry={panel} material={m.navy} />
          <group position={[0, -0.28, 0.66]}>
            <mesh material={m.navy} scale={[1, 1, 0.35]}>
              <sphereGeometry args={[0.17, 32, 20]} />
            </mesh>
            <mesh material={m.violet} position={[0, 0, 0.03]} scale={[1, 1, 0.5]}>
              <sphereGeometry args={[0.1, 32, 20]} />
            </mesh>
          </group>
          <mesh position={[0, -1.46, 0]} rotation={[Math.PI / 2, 0, 0]} material={m.cyan}>
            <torusGeometry args={[0.24, 0.018, 12, 48]} />
          </mesh>
          <mesh position={[0, 0.74, 0]} rotation={[Math.PI / 2, 0, 0]} material={m.navy}>
            <torusGeometry args={[0.3, 0.06, 16, 48]} />
          </mesh>
          <mesh position={[0, 0.86, 0]} material={m.navy}>
            <capsuleGeometry args={[0.2, 0.12, 8, 20]} />
          </mesh>
        </group>

        <Arm side={-1} materials={m} ref={armLeft} />
        <Arm side={1} materials={m} ref={armRight} />

        <group ref={head} position={[0, 0.95, 0]}>
          <group position={[0, 0.7, 0]}>
            <mesh scale={[1, 0.88, 0.93]} material={m.pearl}>
              <sphereGeometry args={[0.9, 64, 48]} />
            </mesh>
            <mesh rotation={[-0.3, 0, 0]} scale={[1.025, 0.9, 0.955]} material={m.navy}>
              <sphereGeometry args={[0.9, 64, 32, 0, Math.PI * 2, 0, 0.95]} />
            </mesh>
            <mesh scale={[1.012, 0.891, 0.941]} material={m.plate}>
              <sphereGeometry
                args={[0.9, 64, 48, Math.PI / 2 - 1.0, 2.0, 0.62, 1.65]}
              />
            </mesh>

            {[-1, 1].map((side, i) => (
              <group key={side}>
                <group
                  ref={(g) => {
                    eyes.current[i] = g;
                  }}
                  position={[side * 0.33, 0.08, 0.775]}
                  rotation={[0.04, side * 0.38, 0]}
                >
                  <mesh scale={[0.165, 0.205, 0.04]} material={m.cyan}>
                    <sphereGeometry args={[1, 40, 28]} />
                  </mesh>
                  <group
                    ref={(g) => {
                      irises.current[i] = g;
                    }}
                  >
                    <mesh position={[0, 0, 0.03]} scale={[0.085, 0.108, 0.03]} material={m.pupil}>
                      <sphereGeometry args={[1, 32, 24]} />
                    </mesh>
                    <mesh position={[-0.045, 0.07, 0.055]} scale={[0.034, 0.034, 0.02]} material={m.white}>
                      <sphereGeometry args={[1, 16, 12]} />
                    </mesh>
                    <mesh position={[0.04, -0.07, 0.05]} scale={[0.016, 0.016, 0.01]} material={m.white}>
                      <sphereGeometry args={[1, 12, 10]} />
                    </mesh>
                  </group>
                </group>

                <mesh
                  ref={(mesh) => {
                    brows.current[i] = mesh;
                  }}
                  position={[side * 0.33, 0.38, 0.7]}
                  rotation={[0, side * 0.5, Math.PI / 2 - 0.55]}
                  material={m.violet}
                >
                  <torusGeometry args={[0.17, 0.012, 8, 24, 1.1]} />
                </mesh>

                <mesh
                  position={[side * 0.5, -0.2, 0.655]}
                  rotation={[0, side * 0.85, 0]}
                  scale={[0.11, 0.065, 0.02]}
                  material={m.blush}
                >
                  <sphereGeometry args={[1, 24, 16]} />
                </mesh>

                <group position={[side * 0.9, 0.02, 0]}>
                  <mesh scale={[0.5, 1, 1]} material={m.navy}>
                    <sphereGeometry args={[0.27, 32, 24]} />
                  </mesh>
                  <mesh
                    position={[side * 0.07, 0, 0]}
                    rotation={[0, Math.PI / 2, 0]}
                    material={m.cyan}
                  >
                    <torusGeometry args={[0.19, 0.018, 10, 40]} />
                  </mesh>
                </group>
              </group>
            ))}

            <group position={[0, -0.34, 0.762]} rotation={[0.24, 0, 0]}>
              <Mouth materials={m} ref={mouth} />
            </group>
          </group>
        </group>

        <mesh ref={halo} position={[0, 1.7, -0.45]} rotation={[1.3, 0, 0]} material={m.violet}>
          <torusGeometry args={[1.2, 0.014, 12, 96]} />
        </mesh>
      </group>

      <mesh ref={scan} rotation={[Math.PI / 2, 0, 0]} visible={false}>
        <torusGeometry args={[1.25, 0.02, 10, 80]} />
        <meshBasicMaterial
          ref={scanMaterial}
          color="#67e8f9"
          transparent
          depthWrite={false}
          blending={THREE.AdditiveBlending}
        />
      </mesh>
    </group>
  );
}
