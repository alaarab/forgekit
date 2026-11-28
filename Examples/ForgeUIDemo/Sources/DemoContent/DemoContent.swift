import ForgeKit

public enum DemoContent {
    public static let diff = ForgePullDiff(text: """
        diff --git a/Greeter.swift b/Greeter.swift
        --- a/Greeter.swift
        +++ b/Greeter.swift
        @@ -1,3 +1,3 @@
         func greet(_ name: String) -> String {
        -    return "Hello"
        +    return "Hello, \\(name)!"
         }
        """, headSHA: nil)

    public static let log = """
        ::group::Build
        \u{1b}[36mCompiling Greeter.swift\u{1b}[0m
        Progress 40%\rProgress 100%
        ::endgroup::
        \u{1b}[1;32mBuild succeeded\u{1b}[0m
        """
}
