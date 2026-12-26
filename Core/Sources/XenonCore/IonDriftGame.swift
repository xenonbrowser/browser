import Foundation

/// Pure, deterministic game engine for the Ion Drift offline mini-game.
public struct IonDriftGame: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case playing
        case gameOver
    }

    public struct Gate: Sendable, Equatable {
        public var x: Double
        public var top: Double
        public var gap: Double
        public var width: Double
        public var passed: Bool

        public init(x: Double, top: Double, gap: Double, width: Double = 16, passed: Bool = false) {
            self.x = x
            self.top = top
            self.gap = gap
            self.width = width
            self.passed = passed
        }
    }

    public struct Photon: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var collected: Bool

        public init(x: Double, y: Double, collected: Bool = false) {
            self.x = x
            self.y = y
            self.collected = collected
        }
    }

    public struct Point: Sendable, Equatable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    public struct SparkParticle: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var vx: Double
        public var vy: Double
        public var life: Double

        public init(x: Double, y: Double, vx: Double, vy: Double, life: Double) {
            self.x = x
            self.y = y
            self.vx = vx
            self.vy = vy
            self.life = life
        }
    }

    public static let playerX: Double = 82
    public static let playerRadius: Double = 11
    public static let defaultHeight: Double = 232

    public private(set) var phase: Phase = .idle
    public var playerY: Double
    public var velocityY: Double = 0
    public private(set) var score: Double = 0
    public var bestScore: Int
    public private(set) var speed: Double = 2.4
    public var gates: [Gate] = []
    public var photons: [Photon] = []
    public var trail: [Point] = []
    public var particles: [SparkParticle] = []
    private var rngState: UInt64

    public var displayScore: Int { Int(score) }

    public init(bestScore: Int = 0, seed: UInt64 = 0x54_58_45_4E_4F_4E, height: Double = defaultHeight) {
        self.bestScore = max(0, bestScore)
        self.playerY = height * 0.5
        self.rngState = seed == 0 ? 1 : seed
    }

    public mutating func resetToIdle(height: Double = defaultHeight) {
        phase = .idle
        playerY = height * 0.5
        velocityY = 0
        score = 0
        speed = 2.4
        gates.removeAll()
        photons.removeAll()
        trail.removeAll()
        particles.removeAll()
    }

    public mutating func start(width: Double, height: Double = defaultHeight) {
        resetToIdle(height: height)
        phase = .playing
        velocityY = -3.8
        let firstX = max(width + 24, 340)
        spawnGate(at: firstX, height: height)
        spawnGate(at: firstX + 162, height: height)
    }

    public mutating func tap(width: Double, height: Double = defaultHeight) {
        switch phase {
        case .idle, .gameOver:
            start(width: width, height: height)
        case .playing:
            velocityY = -4.25
            for _ in 0..<5 {
                particles.append(SparkParticle(
                    x: Self.playerX,
                    y: playerY + (nextUnit() * 6 - 3),
                    vx: -1.4 - nextUnit() * 2.0,
                    vy: nextUnit() * 2.2 - 1.1,
                    life: 1
                ))
            }
        }
    }

    /// Advance one fixed simulation step (~60 Hz, scaled by `dtScale = dt * 60`).
    /// Returns `true` if a new `bestScore` was recorded on game over.
    @discardableResult
    public mutating func step(dt: Double, width: Double, height: Double = defaultHeight) -> Bool {
        guard phase == .playing else { return false }
        let scale = min(max(dt * 60.0, 0.25), 2.0)

        velocityY += 0.21 * scale
        playerY += velocityY * scale
        speed = min(3.8, 2.4 + score * 0.012)
        score += 0.075 * scale

        trail.append(Point(x: Self.playerX, y: playerY))
        if trail.count > 22 { trail.removeFirst(trail.count - 22) }
        for index in trail.indices {
            trail[index].x -= speed * scale
        }

        if let last = gates.last {
            if last.x < width - 148 {
                spawnGate(at: width + 30, height: height)
            }
        } else {
            spawnGate(at: width + 30, height: height)
        }

        var crashed = false
        for index in gates.indices {
            gates[index].x -= speed * scale
            let gate = gates[index]
            if !gate.passed, gate.x + gate.width < Self.playerX {
                gates[index].passed = true
                score += 5
            }
            let hitX = Self.playerX + Self.playerRadius > gate.x
                && Self.playerX - Self.playerRadius < gate.x + gate.width
            if hitX, (playerY - Self.playerRadius < gate.top || playerY + Self.playerRadius > gate.top + gate.gap) {
                crashed = true
            }
        }
        gates.removeAll { $0.x + $0.width <= -24 }

        for index in photons.indices {
            photons[index].x -= speed * scale
            if !photons[index].collected {
                let dx = photons[index].x - Self.playerX
                let dy = photons[index].y - playerY
                if dx * dx + dy * dy < 18 * 18 {
                    photons[index].collected = true
                    score += 10
                    for k in 0..<8 {
                        let angle = (Double(k) / 8.0) * (.pi * 2)
                        particles.append(SparkParticle(
                            x: photons[index].x,
                            y: photons[index].y,
                            vx: cos(angle) * 2.2,
                            vy: sin(angle) * 2.2,
                            life: 1
                        ))
                    }
                }
            }
        }
        photons.removeAll { $0.collected || $0.x <= -12 }

        for index in particles.indices {
            particles[index].x += particles[index].vx * scale
            particles[index].y += particles[index].vy * scale
            particles[index].life -= 0.04 * scale
        }
        particles.removeAll { $0.life <= 0 }

        if playerY < 14 || playerY > height - 14 {
            crashed = true
        }

        if crashed {
            phase = .gameOver
            if displayScore > bestScore {
                bestScore = displayScore
                return true
            }
        }
        return false
    }

    private mutating func spawnGate(at x: Double, height: Double) {
        let gap: Double = 78
        let minTop: Double = 28
        let maxTop = max(minTop + 8, height - gap - 32)
        let top = minTop + nextUnit() * (maxTop - minTop)
        gates.append(Gate(x: x, top: top, gap: gap))
        if nextUnit() < 0.72 {
            photons.append(Photon(
                x: x + 8,
                y: top + gap * 0.5 + (nextUnit() * 18 - 9),
                collected: false
            ))
        }
    }

    private mutating func nextUnit() -> Double {
        // xorshift64* for deterministic, zero-dependency PRNG
        rngState ^= rngState >> 12
        rngState ^= rngState << 25
        rngState ^= rngState >> 27
        let value = rngState &* 2_685_821_657_736_338_717
        return Double(value >> 11) / Double(1 << 53)
    }
}
