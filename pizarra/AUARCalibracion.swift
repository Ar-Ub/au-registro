//
//  AUARCalibracion.swift
//  AU·AR Análisis — Ubicación exacta desde el video (homografía)
//
//  Misma lógica que AU·Pizarra Live (probada con un video sintético: error 0,12 m).
//  Pensado para macOS 13+ con SwiftUI + AVKit. Adaptar nombres a tu proyecto.
//
//  Flujo: pausar en el fotograma → elegir 4+ puntos de referencia y tocarlos en el video
//         → calcular → verificar líneas proyectadas → tocar los pies del jugador
//         → (opcional) foto táctica → guardar x, y en % (0–100) con loc = "video".
//

import SwiftUI
import AVFoundation
import simd

// MARK: - Cancha (metros, 105 × 68). "arriba" = banda izquierda de nuestra cancha (atacamos →)

enum LadoCancha { case derecha, izquierda }

struct PuntoReferencia: Identifiable, Hashable {
    let id: Int
    let nombre: String
    let metros: CGPoint
}

enum Cancha {
    static let largo = 105.0, ancho = 68.0

    /// Puntos del suelo visibles en un plano normal de remate (mitad derecha).
    static let referenciasDerecha: [(String, Double, Double)] = [
        ("Esquina del área grande (arriba)", 88.5, 13.84), ("Esquina del área grande (abajo)", 88.5, 54.16),
        ("Área grande con línea de fondo (arriba)", 105, 13.84), ("Área grande con línea de fondo (abajo)", 105, 54.16),
        ("Esquina del área chica (arriba)", 99.5, 24.84), ("Esquina del área chica (abajo)", 99.5, 43.16),
        ("Área chica con línea de fondo (arriba)", 105, 24.84), ("Área chica con línea de fondo (abajo)", 105, 43.16),
        ("Punto penal", 94, 34), ("Poste (arriba)", 105, 30.34), ("Poste (abajo)", 105, 37.66),
        ("Banderín (arriba)", 105, 0), ("Banderín (abajo)", 105, 68),
        ("Medio campo con banda (arriba)", 52.5, 0), ("Medio campo con banda (abajo)", 52.5, 68), ("Centro del campo", 52.5, 34)
    ]

    static func referencias(_ lado: LadoCancha) -> [PuntoReferencia] {
        referenciasDerecha.enumerated().map { i, r in
            PuntoReferencia(id: i, nombre: r.0,
                            metros: CGPoint(x: lado == .derecha ? r.1 : largo - r.1, y: r.2))
        }
    }

    /// Líneas para dibujar sobre el video y comprobar la calibración.
    static let lineas: [(CGPoint, CGPoint)] = {
        var l: [(CGPoint, CGPoint)] = [
            (.init(x: 0, y: 0), .init(x: 105, y: 0)), (.init(x: 0, y: 68), .init(x: 105, y: 68)),
            (.init(x: 0, y: 0), .init(x: 0, y: 68)), (.init(x: 105, y: 0), .init(x: 105, y: 68)),
            (.init(x: 52.5, y: 0), .init(x: 52.5, y: 68))
        ]
        let areas: [(Double, Double, Double, Double)] = [
            (88.5, 13.84, 105, 13.84), (88.5, 54.16, 105, 54.16), (88.5, 13.84, 88.5, 54.16),
            (99.5, 24.84, 105, 24.84), (99.5, 43.16, 105, 43.16), (99.5, 24.84, 99.5, 43.16)
        ]
        for a in areas {
            l.append((.init(x: a.0, y: a.1), .init(x: a.2, y: a.3)))
            l.append((.init(x: 105 - a.0, y: a.1), .init(x: 105 - a.2, y: a.3)))
        }
        for i in 0..<24 { // círculo central
            let a = Double(i) / 24 * 2 * .pi, b = Double(i + 1) / 24 * 2 * .pi
            l.append((.init(x: 52.5 + 9.15 * cos(a), y: 34 + 9.15 * sin(a)),
                      .init(x: 52.5 + 9.15 * cos(b), y: 34 + 9.15 * sin(b))))
        }
        return l
    }()
}

// MARK: - Homografía imagen → cancha

struct Homografia {
    /// Matriz que lleva (u, v) normalizados (0–1 del fotograma) a (x, y) normalizados (0–1 de la cancha).
    let h: simd_double3x3
    let inversa: simd_double3x3
    /// Error medio en metros sobre los puntos usados (solo con 5 o más puntos).
    let errorMedio: Double?

    /// - Parameters:
    ///   - imagen: puntos tocados en el video, en píxeles del fotograma (no de la vista).
    ///   - cancha: el punto de referencia correspondiente, en metros.
    ///   - tamano: tamaño del fotograma en píxeles (naturalSize del track de video).
    init?(imagen: [CGPoint], cancha: [CGPoint], tamano: CGSize) {
        guard imagen.count == cancha.count, imagen.count >= 4 else { return nil }
        // Ecuaciones normales 8×8 (mínimos cuadrados, h33 = 1) con coordenadas normalizadas.
        var n = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for (pi, pc) in zip(imagen, cancha) {
            let u = Double(pi.x / tamano.width), v = Double(pi.y / tamano.height)
            let x = Double(pc.x) / Cancha.largo, y = Double(pc.y) / Cancha.ancho
            let filas: [([Double], Double)] = [
                ([u, v, 1, 0, 0, 0, -u * x, -v * x], x),
                ([0, 0, 0, u, v, 1, -u * y, -v * y], y)
            ]
            for (a, b) in filas {
                for i in 0..<8 {
                    for j in 0..<8 { n[i][j] += a[i] * a[j] }
                    n[i][8] += a[i] * b
                }
            }
        }
        // Gauss-Jordan con pivoteo parcial.
        for c in 0..<8 {
            var p = c
            for r in (c + 1)..<8 where abs(n[r][c]) > abs(n[p][c]) { p = r }
            guard abs(n[p][c]) > 1e-10 else { return nil } // puntos en línea o repetidos
            n.swapAt(c, p)
            for r in 0..<8 where r != c {
                let f = n[r][c] / n[c][c]
                for k in c..<9 { n[r][k] -= f * n[c][k] }
            }
        }
        let s = (0..<8).map { n[$0][8] / n[$0][$0] }
        // simd usa columnas: columns.0 = primera columna.
        let m = simd_double3x3(columns: (
            SIMD3(s[0], s[3], s[6]),
            SIMD3(s[1], s[4], s[7]),
            SIMD3(s[2], s[5], 1)
        ))
        guard abs(m.determinant) > 1e-14 else { return nil }
        h = m
        inversa = m.inverse

        if imagen.count > 4 {
            var total = 0.0
            for (pi, pc) in zip(imagen, cancha) {
                let r = Homografia.aplicar(m, Double(pi.x / tamano.width), Double(pi.y / tamano.height))
                total += hypot(r.x * Cancha.largo - Double(pc.x), r.y * Cancha.ancho - Double(pc.y))
            }
            errorMedio = total / Double(imagen.count)
        } else {
            errorMedio = nil
        }
    }

    static func aplicar(_ m: simd_double3x3, _ a: Double, _ b: Double) -> (x: Double, y: Double, w: Double) {
        let r = m * SIMD3(a, b, 1)
        return (r.x / r.z, r.y / r.z, r.z)
    }

    /// Píxel del fotograma → metros de la cancha.
    func metros(desde pixel: CGPoint, tamano: CGSize) -> CGPoint {
        let r = Homografia.aplicar(h, Double(pixel.x / tamano.width), Double(pixel.y / tamano.height))
        return CGPoint(x: r.x * Cancha.largo, y: r.y * Cancha.ancho)
    }

    /// Metros de la cancha → píxel del fotograma (nil si queda detrás de la cámara).
    func pixel(desde metros: CGPoint, tamano: CGSize) -> CGPoint? {
        let r = Homografia.aplicar(inversa, Double(metros.x) / Cancha.largo, Double(metros.y) / Cancha.ancho)
        guard r.w > 0 else { return nil }
        return CGPoint(x: r.x * tamano.width, y: r.y * tamano.height)
    }
}

// MARK: - Modelo compatible con AU·Pizarra Live y AU·Stats

struct JugadorFoto: Codable, Hashable {
    enum Tipo: String, Codable { case def, gk, mate } // rival, portero rival, compañero
    var t: Tipo
    var x: Double   // 0–100 (largo, atacamos →)
    var y: Double   // 0–100 (ancho, 0 = banda izquierda)
}

struct UbicacionExacta: Codable {
    var x: Double, y: Double            // 0–100
    var x2: Double?, y2: Double?        // destino del pase, si aplica
    var loc = "video"
    var vt: Double                      // segundo del video
    var snap: [JugadorFoto]?            // foto táctica
}

extension CGPoint {
    /// Metros → porcentaje 0–100 como en la pizarra.
    var aPorcentaje: CGPoint { CGPoint(x: min(max(x / 1.05, 0), 100), y: min(max(y / 0.68, 0), 100)) }
}

// MARK: - Estado de la calibración

@MainActor
final class CalibracionVM: ObservableObject {
    enum Paso { case referencias, jugador, destino, foto }

    @Published var lado: LadoCancha = .derecha
    @Published var marcados: [Int: CGPoint] = [:]       // id referencia → píxel del fotograma
    @Published var seleccion: Int?
    @Published var homografia: Homografia?
    @Published var paso: Paso = .referencias
    @Published var jugador: CGPoint?                     // metros
    @Published var destino: CGPoint?
    @Published var foto: [JugadorFoto] = []
    @Published var tipoFoto: JugadorFoto.Tipo = .def
    let esPase: Bool
    var tamanoFotograma: CGSize = .init(width: 1920, height: 1080)

    init(lado: LadoCancha, esPase: Bool) { self.esPase = esPase; self.lado = lado }

    var referencias: [PuntoReferencia] { Cancha.referencias(lado) }

    func calcular() -> Bool {
        let ids = marcados.keys.sorted()
        let refs = referencias
        guard let H = Homografia(imagen: ids.map { marcados[$0]! },
                                 cancha: ids.map { refs[$0].metros },
                                 tamano: tamanoFotograma) else { return false }
        homografia = H
        paso = .jugador
        return true
    }

    /// Toque en el video, ya convertido a píxeles del fotograma.
    func toque(_ pixel: CGPoint) {
        switch paso {
        case .referencias:
            guard let s = seleccion else { return }
            marcados[s] = pixel; seleccion = nil
        case .jugador:
            guard let H = homografia else { return }
            jugador = H.metros(desde: pixel, tamano: tamanoFotograma)
            paso = esPase ? .destino : .foto
        case .destino:
            guard let H = homografia else { return }
            destino = H.metros(desde: pixel, tamano: tamanoFotograma)
            paso = .foto
        case .foto:
            guard let H = homografia else { return }
            let p = H.metros(desde: pixel, tamano: tamanoFotograma).aPorcentaje
            foto.append(.init(t: tipoFoto, x: Double((p.x * 10).rounded() / 10), y: Double((p.y * 10).rounded() / 10)))
        }
    }

    func resultado(segundoVideo: Double) -> UbicacionExacta? {
        guard let j = jugador?.aPorcentaje else { return nil }
        let d = destino?.aPorcentaje
        return UbicacionExacta(x: Double((j.x * 10).rounded() / 10), y: Double((j.y * 10).rounded() / 10),
                               x2: d.map { Double(($0.x * 10).rounded() / 10) }, y2: d.map { Double(($0.y * 10).rounded() / 10) },
                               vt: segundoVideo, snap: foto.isEmpty ? nil : foto)
    }
}

// MARK: - Capa sobre el video

/// Se coloca encima del reproductor (mismo tamaño). Convierte toques de la vista a píxeles del
/// fotograma respetando el "aspect fit" del video y dibuja la calibración.
struct CapaCalibracion: View {
    @ObservedObject var vm: CalibracionVM

    var body: some View {
        GeometryReader { geo in
            let marco = AVMakeRect(aspectRatio: vm.tamanoFotograma, insideRect: CGRect(origin: .zero, size: geo.size))
            let escala = marco.width / vm.tamanoFotograma.width
            let aVista: (CGPoint) -> CGPoint = { CGPoint(x: marco.minX + $0.x * escala, y: marco.minY + $0.y * escala) }

            Canvas { ctx, _ in
                // Líneas de la cancha proyectadas: deben coincidir con las del video.
                if let H = vm.homografia {
                    var path = Path()
                    for (a, b) in Cancha.lineas {
                        for i in 0..<8 {
                            let p1 = CGPoint(x: a.x + (b.x - a.x) * Double(i) / 8, y: a.y + (b.y - a.y) * Double(i) / 8)
                            let p2 = CGPoint(x: a.x + (b.x - a.x) * Double(i + 1) / 8, y: a.y + (b.y - a.y) * Double(i + 1) / 8)
                            if let q1 = H.pixel(desde: p1, tamano: vm.tamanoFotograma),
                               let q2 = H.pixel(desde: p2, tamano: vm.tamanoFotograma) {
                                path.move(to: aVista(q1)); path.addLine(to: aVista(q2))
                            }
                        }
                    }
                    ctx.stroke(path, with: .color(.yellow.opacity(0.85)), lineWidth: 1.5)
                }
                // Puntos de referencia marcados.
                for (id, px) in vm.marcados {
                    let c = aVista(px)
                    ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12)), with: .color(.green), lineWidth: 2)
                    ctx.draw(Text("\(id + 1)").bold().foregroundColor(.white), at: CGPoint(x: c.x + 10, y: c.y - 10))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { p in
                guard marco.contains(p) else { return }
                vm.toque(CGPoint(x: (p.x - marco.minX) / escala, y: (p.y - marco.minY) / escala))
            }
        }
    }
}

// MARK: - Uso (resumen)
//
// 1. Al pausar:  vm.tamanoFotograma = try await asset.loadTracks(withMediaType: .video).first!.load(.naturalSize)
//                (aplicar preferredTransform si el video está rotado).
// 2. Diagrama:   lista vm.referencias; al tocar uno → vm.seleccion = ref.id; luego el toque en el video lo marca.
// 3. Calcular:   vm.calcular() con 4+ puntos. Si devuelve false → puntos en línea o repetidos.
// 4. Verificar:  mostrar vm.homografia?.errorMedio (con 5+ puntos); si > 1,5 m, recalibrar.
// 5. Guardar:    vm.resultado(segundoVideo: player.currentTime().seconds) → actualizar la acción:
//                x, y (y x2, y2 en pases), loc = "video", vt, snap. Recalcular el xG.
// 6. Reusar:     mientras la cámara no se mueva ni cambie el zoom, la misma homografía sirve
//                para otras acciones del mismo plano.
