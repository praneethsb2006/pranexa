import * as THREE from "three";

export type TutorMaterials = ReturnType<typeof createTutorMaterials>;

export function updateMaterials(
  materials: TutorMaterials,
  appear: number,
  glow: number,
  smile: number,
  mouthLevel: number,
) {
  for (const material of materials.dissolve) material.opacity = appear;
  materials.violet.emissiveIntensity = 1.5 + glow * 1.3 + mouthLevel * 0.6;
  materials.cyan.emissiveIntensity = 1.8 + glow * 1.0;
  materials.blush.opacity = 0.32 * smile * appear;
}

// Surface materials for the tutor. The "dissolve" list fades in with a dithered
// alpha hash, which avoids the sorting artifacts of ordinary transparency.
export function createTutorMaterials() {
  const pearl = new THREE.MeshPhysicalMaterial({
    color: "#f3f0fb",
    roughness: 0.3,
    metalness: 0.04,
    clearcoat: 1,
    clearcoatRoughness: 0.18,
    sheen: 0.7,
    sheenColor: new THREE.Color("#c4b5fd"),
  });
  const navy = new THREE.MeshPhysicalMaterial({
    color: "#141c48",
    roughness: 0.38,
    metalness: 0.35,
    clearcoat: 1,
    clearcoatRoughness: 0.25,
  });
  const plate = new THREE.MeshPhysicalMaterial({
    color: "#050920",
    roughness: 0.1,
    metalness: 0.55,
    clearcoat: 1,
    clearcoatRoughness: 0.05,
  });
  const violet = new THREE.MeshStandardMaterial({
    color: "#a78bfa",
    emissive: "#8b5cf6",
    emissiveIntensity: 2,
    roughness: 0.4,
  });
  const cyan = new THREE.MeshStandardMaterial({
    color: "#67e8f9",
    emissive: "#22d3ee",
    emissiveIntensity: 2.2,
    roughness: 0.4,
  });
  const white = new THREE.MeshBasicMaterial({ color: "#ffffff" });
  const pupil = new THREE.MeshBasicMaterial({ color: "#0b1038" });
  const mouthInside = new THREE.MeshBasicMaterial({
    color: "#4a1257",
    side: THREE.DoubleSide,
  });
  const lip = new THREE.MeshBasicMaterial({
    color: "#f0e4ff",
    side: THREE.DoubleSide,
  });
  const blush = new THREE.MeshBasicMaterial({
    color: "#c084fc",
    transparent: true,
    opacity: 0,
    depthWrite: false,
  });

  const dissolve = [pearl, navy, plate, violet, cyan, white, pupil, lip];
  for (const material of dissolve) material.alphaHash = true;

  const all = [...dissolve, mouthInside, blush];
  return {
    pearl,
    navy,
    plate,
    violet,
    cyan,
    white,
    pupil,
    mouthInside,
    lip,
    blush,
    dissolve,
    dispose: () => all.forEach((m) => m.dispose()),
  };
}
