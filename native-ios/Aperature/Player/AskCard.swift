import UIKit

// A question from the page over the picture (the page itself is under the player): a title, a line or two and two buttons,
// as the website's .ask-card. The video goes on behind it. Unanswered, it goes away by itself.
final class AskCard: UIView {
    private let titleLabel = UILabel(), textLabel = UILabel()
    private let yesButton = UIButton(type: .system), noButton = UIButton(type: .system)
    private var done: ((String) -> Void)?
    private var timer: Timer?
    private let pad: CGFloat = 16, buttonH: CGFloat = 44

    init(title: String, text: String, yes: String, no: String, secs: Double, done: @escaping (String) -> Void) {
        self.done = done
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 0.094, green: 0.094, blue: 0.106, alpha: 0.97)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 16, weight: .bold)
        titleLabel.textColor = .white
        textLabel.text = text
        textLabel.font = .systemFont(ofSize: 14)
        textLabel.textColor = UIColor(white: 0.72, alpha: 1)
        for l in [titleLabel, textLabel] { l.numberOfLines = 0; addSubview(l) }
        style(yesButton, yes, back: UIColor(white: 0.96, alpha: 1), fore: .black)
        style(noButton, no, back: UIColor(white: 0.18, alpha: 1), fore: .white)
        yesButton.addTarget(self, action: #selector(tapYes), for: .touchUpInside)
        noButton.addTarget(self, action: #selector(tapNo), for: .touchUpInside)
        timer = Timer.scheduledTimer(withTimeInterval: max(5, secs), repeats: false) { [weak self] _ in self?.answer("") }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { timer?.invalidate() }

    private func style(_ b: UIButton, _ text: String, back: UIColor, fore: UIColor) {
        b.setTitle(text, for: .normal)
        b.setTitleColor(fore, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        b.backgroundColor = back
        b.layer.cornerRadius = 11
        addSubview(b)
    }
    private func textHeight(_ l: UILabel, _ w: CGFloat) -> CGFloat {
        ceil(l.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height)
    }
    func height(width: CGFloat) -> CGFloat {
        let w = width - 2 * pad
        return pad + textHeight(titleLabel, w) + 6 + textHeight(textLabel, w) + 14 + buttonH + pad
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width - 2 * pad, th = textHeight(titleLabel, w), bh = textHeight(textLabel, w), half = (w - 8) / 2
        titleLabel.frame = CGRect(x: pad, y: pad, width: w, height: th)
        textLabel.frame = CGRect(x: pad, y: pad + th + 6, width: w, height: bh)
        let y = textLabel.frame.maxY + 14
        yesButton.frame = CGRect(x: pad, y: y, width: half, height: buttonH)
        noButton.frame = CGRect(x: pad + half + 8, y: y, width: half, height: buttonH)
    }

    @objc private func tapYes() { answer("yes") }
    @objc private func tapNo() { answer("no") }
    // once: a button, "" (no answer in time, or the player closed) or "wait" (it can't be seen now: the page asks later)
    func answer(_ v: String) {
        guard let d = done else { return }
        done = nil
        timer?.invalidate()
        removeFromSuperview()
        d(v)
    }
}
