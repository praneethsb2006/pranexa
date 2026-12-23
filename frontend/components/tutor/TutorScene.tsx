"use client";

import { Canvas, useFrame, useThree } from "@react-three/fiber";
import { Environment, Lightformer, Sparkles } from "@react-three/drei";
import { useEffect, type RefObject } from "react";
import TutorCharacter from "./TutorCharacter";
import type { TutorAnim } from "./types";

// Keeps the whole character (including outstretched arms) in frame on narrow
// screens by moving the camera back as the canvas gets taller than it is wide.
function CameraRig() {
  const camera = useThree((s) => s.camera);
  const aspect = useThree((s) => s.size.width / Math.max(1, s.size.height));
  const invalidate = useThree((s) => s.invalidate);

  useFrame(() => {
    const distance = Math.max(8.4, 7.4 / Math.max(0.3, aspect));
    camera.position.set(0, 0.55, distance);
    camera.lookAt(0, 0.35, 0);
  });

  useEffect(() => invalidate(), [aspect, invalidate]);
  return null;
}

// Re-renders a few times after mount so a motion-free (static) pose still gets
// drawn once the environment map has finished building.
function StaticRefresh({ active }: { active: boolean }) {
  const invalidate = useThree((s) => s.invalidate);
  useEffect(() => {
    if (!active) return;
    const ids = [0, 150, 500, 1200].map((ms) => window.setTimeout(invalidate, ms));
    return () => ids.forEach((id) => window.clearTimeout(id));
  }, [active, invalidate]);
  return null;
}

export default function TutorScene({
  anim,
  animated,
  onContextLost,
  onReady,
}: {
  anim: RefObject<TutorAnim>;
  animated: boolean;
  onContextLost: () => void;
  onReady: () => void;
}) {
  return (
    <Canvas
      frameloop={animated ? "always" : "demand"}
      dpr={[1, 1.75]}
      camera={{ fov: 35, position: [0, 0.55, 8.4], near: 0.1, far: 50 }}
      gl={{ antialias: true, alpha: true, powerPreference: "high-performance" }}
      onCreated={({ gl }) => {
        gl.domElement.addEventListener("webglcontextlost", (event) => {
          event.preventDefault();
          onContextLost();
        });
        // Give shaders and the environment map a moment before the intro starts.
        window.setTimeout(onReady, 700);
      }}
    >
      <CameraRig />
      <StaticRefresh active={!animated} />

      <ambientLight intensity={0.45} />
      <directionalLight position={[2.5, 4, 5]} intensity={2.4} color="#ffffff" />
      <pointLight position={[-4, 1.5, -1.5]} intensity={60} color="#8b5cf6" distance={14} />
      <pointLight position={[4, 1.5, -1.5]} intensity={55} color="#22d3ee" distance={14} />
      <pointLight position={[0, -1.2, 3]} intensity={10} color="#a78bfa" distance={10} />

      <Environment resolution={256} frames={1}>
        <Lightformer form="rect" intensity={2.4} position={[0, 3, 4]} scale={[9, 3, 1]} color="#ffffff" />
        <Lightformer form="rect" intensity={1.8} position={[-5, 1, 2]} rotation-y={Math.PI / 2} scale={[3, 7, 1]} color="#a78bfa" />
        <Lightformer form="rect" intensity={1.8} position={[5, 1, 2]} rotation-y={-Math.PI / 2} scale={[3, 7, 1]} color="#22d3ee" />
        <Lightformer form="rect" intensity={0.8} position={[0, -4, 2]} rotation-x={Math.PI / 2} scale={[8, 3, 1]} color="#6d28d9" />
      </Environment>

      <TutorCharacter anim={anim} />

      <Sparkles
        count={55}
        scale={[7, 5.5, 3]}
        position={[0, 0.4, -0.3]}
        size={2.4}
        speed={animated ? 0.35 : 0}
        opacity={0.7}
        color="#c4b5fd"
      />
    </Canvas>
  );
}
