# frozen_string_literal: true

require "spec_helper"

RSpec.describe ErbCheck::RbsType do
  def sorbet(rbs) = described_class.to_sorbet(rbs).map { |p| p.is_a?(Array) ? rbs.byteslice(*p) : p }.join

  # Sorbet's own RBS comment translation (sorbet.org/docs/rbs-support).
  TRANSLATIONS = {
    "Post" => "Post", "::Blog::Post" => "::Blog::Post", "Post?" => "T.nilable(Post)", "Post | String" => "T.any(Post, String)",
    "Post & Comparable" => "T.all(Post, Comparable)", "bool" => "T::Boolean", "untyped" => "T.untyped", "nil" => "NilClass",
    "top" => "T.anything", "bot" => "T.noreturn", "self" => "T.self_type", "instance" => "T.attached_class",
    "true" => "TrueClass", "false" => "FalseClass", "singleton(Post)" => "T.class_of(Post)",
    "Array[Post]" => "T::Array[Post]", "::Hash[Symbol, untyped]" => "T::Hash[Symbol, T.untyped]", "Set[Post]" => "T::Set[Post]",
    "Enumerator::Lazy[Post]" => "T::Enumerator::Lazy[Post]", "Array" => "Array", "Box[Post]" => "Box[Post]",
    "[Post, Integer]" => "[Post, Integer]", "{ id: Integer, name: String? }" => "{id: Integer, name: T.nilable(String)}",
    "^(Post, Integer) -> String" => "T.proc.params(arg0: Post, arg1: Integer).returns(String)", "^() -> void" => "T.proc.void",
    "(Post | String)?" => "T.nilable(T.any(Post, String))"
  }.freeze

  it "translates RBS to the Sorbet type Sorbet's RBS comments give" do
    TRANSLATIONS.each { |rbs, expected| expect(sorbet(rbs)).to eq(expected), rbs }
  end

  it "copies each class name from the RBS, so an error in it points at the name as written" do
    expect(described_class.to_sorbet("Array[::Post]?")).to eq(["T.nilable(", "T::Array", "[", [6, 6], "]", ")"])
  end

  it "refuses what isn't RBS, and what Sorbet doesn't support in a local's type, with the reason" do
    { "Array<Post>" => /isn't an RBS type/, "Post junk" => /isn't an RBS type/, "1" => /literal type `1`/,
      "_Each" => /doesn't support `_Each`/, "my_alias" => /doesn't support/, "void" => /doesn't support/, "class" => /doesn't support/,
      "{ ?id: Integer }" => /optional record fields/, "^(?Post) -> void" => /required positional/ }.each do |rbs, reason|
      expect { described_class.to_sorbet(rbs) }.to raise_error(described_class::Unsupported, reason), rbs
    end
  end

  it "writes a Sorbet type as RBS that translates back to it" do
    {
      "::Post" => "::Post", "T.nilable(::Post)" => "::Post?", "T::Boolean" => "bool", "T.nilable(T::Boolean)" => "bool?",
      "T.any(::Post, ::String)" => "::Post | ::String", "T.nilable(T.any(::Post, ::String))" => "(::Post | ::String)?",
      "T.all(::A, T.any(::B, ::C))" => "::A & (::B | ::C)", "T::Array[T.nilable(::Post)]" => "Array[::Post?]",
      "T::Hash[Symbol, T.untyped]" => "Hash[Symbol, untyped]", "::NilClass" => "nil", "T.class_of(::Post)" => "singleton(::Post)",
      "[::Post, Integer]" => "[::Post, Integer]", "{ id: Integer }" => "{ id: Integer }", "Box[::Post]" => "Box[::Post]",
      "T.anything" => "top", "T.nilable(T.nilable(::Post))" => "::Post?"
    }.each do |type, rbs|
      expect(described_class.from_sorbet(type)).to eq(rbs), type
      expect(sorbet(rbs).delete(" ")).to eq(type.sub("T.nilable(T.nilable(::Post))", "T.nilable(::Post)").sub("::NilClass", "NilClass").delete(" ")), rbs
    end
    ["T.proc.void", "T.type_parameter(:U)", "foo(1)", "::Post; ::String"].each do |type|
      expect { described_class.from_sorbet(type) }.to raise_error(described_class::Unsupported), type
    end
  end
end
