"use client";

import { useImperativeHandle, useState, type Ref } from "react";
import * as THREE from "three";
import type { TutorMaterials } from "./materials";

const N = 24;

// Sets the openness (0..1) and smile (0..1) of the mouth.
export type MouthHandle = (open: number, smile: number) => void;

function makeStrip() {
  const geometry = new THREE.BufferGeometry();
  geometry.setAttribute(
    "position",
    new THREE.BufferAttribute(new Float32Array((N + 1) * 2 * 3), 3),
  );
  const index: number[] = [];
  for (let i = 0; i < N; i++) {
    const a = i * 2;
    index.push(a, a + 1, a + 2, a + 1, a + 3, a + 2);
  }
  geometry.setIndex(index);
  return geometry;
}

function write(
  geometry: THREE.BufferGeometry,
  i: number,
  row: 0 | 1,
  x: number,
  y: number,
  z: number,
) {
  const array = geometry.attributes.position.array as Float32Array;
  const o = (i * 2 + row) * 3;
  array[o] = x;
  array[o + 1] = y;
  array[o + 2] = z;
}

// A mouth rebuilt every frame from a smile curve and an opening, so it can move
// smoothly between a closed smile and an open mouth.
export function Mouth({
  materials,
  ref,
}: {
  materials: TutorMaterials;
  ref: Ref<MouthHandle>;
}) {
  const [inside] = useState(makeStrip);
  const [upper] = useState(makeStrip);
  const [lower] = useState(makeStrip);

  useImperativeHandle(
    ref,
    () => (open: number, smile: number) => {
      const width = 0.27 * (1 - 0.12 * open) * (0.95 + 0.1 * smile);
      const corner = 0.03 + 0.08 * smile;
      for (let i = 0; i <= N; i++) {
        const t = -1 + (2 * i) / N;
        const x = t * width;
        const z = -0.45 * x * x;
        const upperY = corner * t * t;
        const lowerY =
          upperY - open * 0.15 * Math.pow(Math.max(0, 1 - t * t), 0.7);
        const lip = 0.012 * (0.35 + 0.65 * (1 - t * t));

        write(inside, i, 0, x, upperY, z);
        write(inside, i, 1, x, lowerY, z);
        write(upper, i, 0, x, upperY + lip, z + 0.002);
        write(upper, i, 1, x, upperY - lip, z + 0.002);
        write(lower, i, 0, x, lowerY + lip, z + 0.002);
        write(lower, i, 1, x, lowerY - lip, z + 0.002);
      }
      for (const g of [inside, upper, lower]) {
        g.attributes.position.needsUpdate = true;
      }
    },
    [inside, upper, lower],
  );

  return (
    <group>
      <mesh geometry={inside} material={materials.mouthInside} frustumCulled={false} />
      <mesh geometry={upper} material={materials.lip} frustumCulled={false} />
      <mesh geometry={lower} material={materials.lip} frustumCulled={false} />
    </group>
  );
}
