"use client";

import { useImperativeHandle, useRef, type Ref } from "react";
import type * as THREE from "three";
import type { TutorMaterials } from "./materials";
import type { ArmPose } from "./types";

export type ArmHandle = {
  apply: (pose: ArmPose, time: number) => void;
};

type FingerSpec = {
  // Offset across the palm, measured toward the thumb side of the hand.
  x: number;
  lengths: [number, number, number];
  radius: number;
};

// index, middle, ring, pinky
const FINGERS: FingerSpec[] = [
  { x: 0.058, lengths: [0.085, 0.065, 0.055], radius: 0.026 },
  { x: 0.0, lengths: [0.095, 0.072, 0.06], radius: 0.027 },
  { x: -0.058, lengths: [0.088, 0.066, 0.055], radius: 0.025 },
  { x: -0.11, lengths: [0.07, 0.052, 0.044], radius: 0.022 },
];
const THUMB_LENGTHS: [number, number] = [0.075, 0.062];

function Segment({
  length,
  radius,
  material,
}: {
  length: number;
  radius: number;
  material: THREE.Material;
}) {
  return (
    <mesh position={[0, -length / 2, 0]} material={material}>
      <capsuleGeometry args={[radius, Math.max(0.001, length - radius), 6, 14]} />
    </mesh>
  );
}

function Finger({
  spec,
  side,
  groups,
  material,
}: {
  spec: FingerSpec;
  side: 1 | -1;
  groups: (g: THREE.Group | null) => void;
  material: THREE.Material;
}) {
  const [l1, l2, l3] = spec.lengths;
  const r = spec.radius;
  return (
    <group ref={groups} position={[-side * spec.x, -0.2, 0]}>
      <Segment length={l1} radius={r} material={material} />
      <group position={[0, -l1, 0]}>
        <Segment length={l2} radius={r * 0.92} material={material} />
        <group position={[0, -l2, 0]}>
          <Segment length={l3} radius={r * 0.84} material={material} />
        </group>
      </group>
    </group>
  );
}

function Hand({
  side,
  materials,
  ref,
}: {
  side: 1 | -1;
  materials: TutorMaterials;
  ref: Ref<ArmHandle["apply"]>;
}) {
  const fingerRoots = useRef<(THREE.Group | null)[]>([]);
  const thumbRoot = useRef<THREE.Group>(null);

  useImperativeHandle(
    ref,
    () => (pose: ArmPose) => {
      FINGERS.forEach((spec, i) => {
        const root = fingerRoots.current[i];
        if (!root) return;
        const curl = pose.curl[i + 1];
        const [f0, f1, f2] = [root, root.children[1], root.children[1]?.children[1]];
        f0.rotation.x = -curl * 1.15;
        f0.rotation.z = -side * spec.x * pose.spread * 2.2;
        if (f1) f1.rotation.x = -curl * 1.5;
        if (f2) f2.rotation.x = -curl * 1.0;
      });
      const thumb = thumbRoot.current;
      if (thumb) {
        const curl = pose.curl[0];
        thumb.rotation.x = -curl * 0.8;
        thumb.rotation.z = -side * (0.65 + pose.spread * 0.35 - curl * 0.35);
        const tip = thumb.children[1];
        if (tip) tip.rotation.x = -curl * 0.9;
      }
    },
    [side],
  );

  return (
    <group>
      <mesh position={[0, -0.115, 0]} scale={[1, 1.15, 0.52]} material={materials.pearl}>
        <sphereGeometry args={[0.105, 28, 20]} />
      </mesh>
      {FINGERS.map((spec, i) => (
        <Finger
          key={i}
          spec={spec}
          side={side}
          groups={(g) => {
            fingerRoots.current[i] = g;
          }}
          material={materials.pearl}
        />
      ))}
      <group ref={thumbRoot} position={[side * -0.085, -0.12, 0.012]}>
        <Segment length={THUMB_LENGTHS[0]} radius={0.03} material={materials.pearl} />
        <group position={[0, -THUMB_LENGTHS[0], 0]}>
          <Segment length={THUMB_LENGTHS[1]} radius={0.027} material={materials.pearl} />
        </group>
      </group>
    </group>
  );
}

export function Arm({
  side,
  materials,
  ref,
}: {
  side: 1 | -1;
  materials: TutorMaterials;
  ref: Ref<ArmHandle>;
}) {
  const shoulder = useRef<THREE.Group>(null);
  const elbow = useRef<THREE.Group>(null);
  const wrist = useRef<THREE.Group>(null);
  const hand = useRef<ArmHandle["apply"]>(null);

  useImperativeHandle(
    ref,
    () => ({
      apply: (pose, time) => {
        const wave = Math.sin(time * 11);
        const talk = Math.sin(time * 2.1);
        if (shoulder.current) {
          shoulder.current.rotation.set(
            pose.shoulderX + Math.sin(time * 1.1 + 1) * 0.035 * pose.sway,
            pose.shoulderY,
            pose.shoulderZ + wave * 0.05 * pose.wave,
          );
        }
        if (elbow.current) {
          elbow.current.rotation.set(
            pose.elbowX,
            0,
            pose.elbowZ + side * (wave * 0.42 * pose.wave + talk * 0.12 * pose.sway),
          );
        }
        if (wrist.current) {
          wrist.current.rotation.set(
            pose.wristX,
            0,
            pose.wristZ +
              side * (Math.sin(time * 11 - 0.8) * 0.24 * pose.wave +
                Math.sin(time * 2.6 + 1) * 0.1 * pose.sway),
          );
        }
        hand.current?.(pose, time);
      },
    }),
    [side],
  );

  return (
    <group ref={shoulder} position={[side * 0.74, 0.38, 0]}>
      <mesh material={materials.pearl}>
        <sphereGeometry args={[0.2, 32, 24]} />
      </mesh>
      <mesh position={[0, -0.31, 0]} material={materials.pearl}>
        <capsuleGeometry args={[0.105, 0.4, 10, 24]} />
      </mesh>
      <group ref={elbow} position={[0, -0.62, 0]}>
        <mesh material={materials.pearl}>
          <sphereGeometry args={[0.108, 24, 18]} />
        </mesh>
        <mesh position={[0, -0.3, 0]} material={materials.pearl}>
          <capsuleGeometry args={[0.092, 0.3, 10, 24]} />
        </mesh>
        <group ref={wrist} position={[0, -0.6, 0]}>
          <mesh rotation={[Math.PI / 2, 0, 0]} material={materials.navy}>
            <torusGeometry args={[0.088, 0.032, 14, 32]} />
          </mesh>
          <Hand side={side} materials={materials} ref={hand} />
        </group>
      </group>
    </group>
  );
}
