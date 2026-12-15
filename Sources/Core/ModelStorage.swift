import Foundation

/// Où vivent les modèles sur le disque, et ce que l'app pèse en mémoire.
public enum ModelStorage {
    public static var classifierDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--mlx-community--embeddinggemma-2-4bit", isDirectory: true)
    }

    /// Taille réelle sur disque, `nil` si le dossier n'existe pas. Les liens symboliques du cache
    /// Hugging Face ne sont pas suivis : chaque fichier n'est compté qu'une fois.
    public static func diskBytes(at url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard FileManager.default.fileExists(atPath: url.path),
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        else { return nil }
        var total: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total > 0 ? total : nil
    }

    /// Empreinte mémoire du processus, celle qu'affiche le Moniteur d'activité.
    public static func memoryFootprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }
}
