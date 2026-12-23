import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  allowedDevOrigins: ["192.168.56.1"],
  ...(process.env.PRANEXA_MOBILE_EXPORT === "1"
    ? {
        output: "export",
        trailingSlash: true,
        distDir: "mobile-out",
      }
    : {}),
};

export default nextConfig;