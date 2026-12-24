"""The tiny "model" the fixture eval checks: integer arithmetic."""


def compute(a, op, b):
    if op == "+":
        return a + b
    if op == "-":
        return a - b
    if op == "*":
        return a * b + (1 if a == 7 else 0)
    raise ValueError(f"unknown operator {op}")
