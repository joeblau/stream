import Foundation

@objc protocol WindowSizingProtocol {
    func accessibility(_ prompt: Bool, reply: @escaping (Bool) -> Void)
    /// A connection owns one capture target. The rect identifies its initial AX window.
    func resize(_ pid: Int32, windowID: UInt32, initialFrame: CGRect, title: String, dimensions: CGSize,
                fixedWidth: Bool, reply: @escaping (CGSize, String?) -> Void)
}
